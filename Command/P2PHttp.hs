{- git-annex command
 -
 - Copyright 2024-2026 Joey Hess <id@joeyh.name>
 -
 - Licensed under the GNU AGPL version 3 or higher.
 -}

{-# LANGUAGE DataKinds #-}
{-# LANGUAGE TypeOperators #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE CPP #-}

module Command.P2PHttp where

import Command hiding (jobsOption, cpusOption)
import P2P.Http.Server
import P2P.Http.ServerLog
import P2P.Http.Types.State
import P2P.Http.Types.ServedRepo
import P2P.Http.ServedRepo
import P2P.Http.Url
import P2P.Http.Workers
import qualified P2P.Protocol as P2P
import Database.RepoIndex
import Utility.Env
import Utility.Debug
import Annex.UUID
import Annex.Concurrent
import Types.Concurrency
import qualified Annex
import Utility.FileMode

import Servant
import qualified Network.Wai.Handler.Warp as Warp
import qualified Network.Wai.Handler.WarpTLS as Warp
import Network.Socket (PortNumber)
import qualified Network.Socket as Socket
import qualified Data.Map as M
import Data.String
import Control.Concurrent.STM

cmd :: Command
cmd = noMessages $ dontCheck repoExists $ 
	noRepo (startIO <$$> optParser) $
		command "p2phttp" SectionPlumbing
			"communicate in P2P protocol over http"
			paramNothing (startAnnex <$$> optParser)

data Options = Options
	{ portOption :: Maybe PortNumber
	, bindOption :: Maybe String
	, socketOption :: Maybe FilePath
	, certFileOption :: Maybe FilePath
	, privateKeyFileOption :: Maybe FilePath
	, chainFileOption :: [FilePath]
	, authEnvOption :: Bool
	, authEnvHttpOption :: Bool
	, unauthReadOnlyOption :: Bool
	, unauthAppendOnlyOption :: Bool
	, unauthNoLockingOption :: Bool
	, wideOpenOption :: Bool
	, maxActiveReposOption :: Maybe Int
	, workerPoolSizeOption :: Maybe Int
	, proxyConnectionsOption :: Maybe Int
	, jobsOption :: Maybe Concurrency
	, clusterJobsOption :: Maybe Int
	, cpusOption :: Maybe Cpus
	, lockedFilesOption :: Maybe Integer
	, directoryOption :: [FilePath]
	, indexLocationOption :: Maybe FilePath
	, addIndexOption :: Bool
	, removeIndexOption :: Maybe FilePath
	, listIndexOption :: Bool
	, serverlogOption :: Maybe FilePath
	, insecureOption :: Bool
	}

optParser :: CmdParamsDesc -> Parser Options
optParser _ = Options
	<$> optional (option auto
		( long "port" <> metavar paramNumber
		<> help "specify port to listen on"
		))
	<*> optional (strOption
		( long "bind" <> metavar paramAddress
		<> help "specify address to bind to"
		))
	<*> optional (strOption
		( long "socket" <> metavar paramPath
		<> help "bind to unix domain socket"
		))
	<*> optional (strOption
		( long "certfile" <> metavar paramFile
		<> help "TLS certificate file for HTTPS"
		))
	<*> optional (strOption
		( long "privatekeyfile" <> metavar paramFile
		<> help "TLS private key file for HTTPS"
		))
	<*> many (strOption
		( long "chainfile" <> metavar paramFile
		<> help "TLS chain file"
		))
	<*> switch
		( long "authenv"
		<> help "authenticate users from environment (https only)"
		)
	<*> switch
		( long "authenv-http"
		<> help "authenticate users from environment (including http)"
		)
	<*> switch
		( long "unauth-readonly"
		<> help "allow unauthenticated users to read the repository"
		)
	<*> switch
		( long "unauth-appendonly"
		<> help "allow unauthenticated users to read and append to the repository"
		)
	<*> switch
		( long "unauth-nolocking"
		<> help "prevent unauthenticated users from locking content in the repository"
		)
	<*> switch
		( long "wideopen"
		<> help "give unauthenticated users full read+write access"
		)
	<*> optional (option auto
		( long "activerepositories" <> metavar paramNumber
		<> help "maximum number of repositories that can be served at the same time"
		))
	<*> optional (option auto
		( long "workerpool" <> metavar paramNumber
		<> help "size of the worker pools of active repositories"
		))
	<*> optional (option auto
		( long "proxyconnections" <> metavar paramNumber
		<> help "maximum number of idle connections when proxying"
		))
	<*> optional jobsOptionParser
	<*> optional (option auto
		( long "clusterjobs" <> metavar paramNumber
		<> help "number of concurrent node accesses per connection"
		))
	<*> optional cpusOptionParser
	<*> optional (option auto
		( long "lockedfiles" <> metavar paramNumber
		<> help "number of content files that can be locked"
		))
	<*> many (strOption
		( long "directory" <> metavar paramPath
		<> help "serve repositories in subdirectories of a directory"
		))
	<*> optional (strOption
		( long "indexlocation" <> metavar paramPath
		<> help "serve repositories listed in the index at this location"
		))
	<*> switch
		( long "addindex"
		<> help "add current repository or repositories in --directory to the index"
		)
	<*> optional (strOption
		( long "removeindex" <> metavar paramPath
		<> help "remove a repository from the index"
		))
	<*> switch
		( long "listindex"
		<> help "list the repositories in the index"
		)
	<*> optional (strOption
		( long "serverlog" <> metavar paramPath
		<> help "write a server log to a file"
		))
	<*> switch
		( long "insecure"
		<> help "allow insecure configuration"
		)

startAnnex :: Options -> Annex ()
startAnnex o
	| not (null (directoryOption o)) || isJust (indexLocationOption o) || listIndexOption o =
		liftIO $ startIO o
	| otherwise = ifM ((/=) NoUUID <$> getUUID)
		( if addIndexOption o
			then addindex
			else case removeIndexOption o of
				Just p -> liftIO $ removeIndex o (toOsPath p)
				Nothing -> runserver
		-- Run in a git repository that is not a git-annex repository.
		, liftIO $ startIO o 
		)
  where
	runserver = startConcurrency serverStages $ do
		jobscounter <- liftIO . mkJobsCounter =<< getConcurrency
		debugenabled <- Annex.getRead Annex.debugenabled
		debugselector <- Annex.getRead Annex.debugselector
		opts <- liftIO $ mkPerRepoServerStateOpts
			jobscounter noUpdateRepos
			debugenabled debugselector o
		servedrepo <- liftIO . singleServedRepo =<< Annex.gitRepo
		st <- liftIO $ mkP2PHttpServerState opts Nothing [servedrepo]
		liftIO $ runServer o st
	addindex = do
		r <- Annex.gitRepo
		liftIO $ addIndex o $ addRepoIndex r

startIO :: Options -> IO ()
startIO o
	| listIndexOption o = listIndex o
	| addIndexOption o = add
	| otherwise = case removeIndexOption o of
		Just p -> removeIndex o (toOsPath p)
		Nothing -> go
  where
	add
		| null (directoryOption o) =
				giveup "Provide --directory to specify which git-annex repositories to add to the index."
		| otherwise =
			addIndex o $ \dbh ->
				forM_ (directoryOption o) $
					addDirectoryIndex dbh . toOsPath

	go
		| null (directoryOption o) =
			case indexLocationOption o of
				Nothing -> giveup "Provide --directory or --indexlocation to specify which git-annex repositories to serve."
				Just indexloc -> runindex False indexloc
		| otherwise = case indexLocationOption o of
			Nothing -> runnoindex
			Just indexloc -> runindex True indexloc
	
	dirs = map toOsPath $ directoryOption o

	runnoindex = run (findServedRepos dirs) (updateReposDirs dirs) Nothing

	runindex createdb indexloc = withDb createdb (toOsPath indexloc) $ \dbh ->
		run indexedServedRepos 
			(updateDirectoryIndex dbh dirs)
			(Just dbh)

	run listrepos updaterepos dbh = 
		runServer o =<< mkserverstate listrepos updaterepos dbh

	mkserverstate listrepos updaterepos dbh = do
		debugselector <- getDebugSelector
		let debugenabled = case debugselector of
			NoDebugSelector -> False
			DebugSelector _ -> True
		jobscounter <- mkJobsCounter (fromMaybe NonConcurrent (jobsOption o))
		opts <- mkPerRepoServerStateOpts
			jobscounter updaterepos
			debugenabled debugselector o
		repos <- listrepos
		mkP2PHttpServerState opts dbh repos

-- Disable Warp's slowloris attack prevention. Since the web server
-- only allows serving -J jobs at a time, and blocks when an additional 
-- request is received, that can result in there being no network traffic
-- for a period of time, which triggers the slowloris attack prevention.
--
-- The implementation of the P2P http server is not exception safe enough
-- to deal with Response handlers being killed at any point by warp.
--
-- It would be better to use pauseTimeout, so that slowloris attacks in 
-- making the request are prevented. But, it does not work! See
-- https://github.com/yesodweb/wai/issues/1058
disableSlowlorisPrevention :: Warp.Settings -> Warp.Settings
disableSlowlorisPrevention = Warp.setTimeout onemonth
  where
	-- Using maxBound on 32 bit arm seems to cause an immediate
	-- timeout, maybe warp multiplies and it overflows the Int.
	-- One month is enough.
	onemonth = 30 * 24 * 60 * 60

runServer :: Options -> TMVar P2PHttpServerState -> IO ()
runServer o mstv = go `finally` serverShutdownCleanup mstv
  where
	go = do
		logger <- mkServerLogger (toOsPath <$> serverlogOption o)
		let settings = Warp.setPort port $
			Warp.setHost host $
			Warp.setLogger logger $
			disableSlowlorisPrevention $
			Warp.defaultSettings
		case (certFileOption o, privateKeyFileOption o) of
			(Nothing, Nothing) -> case socketOption o of
				Nothing -> Warp.runSettings settings app
				Just socketpath -> 
					withsocket socketpath $ \sock ->
						Warp.runSettingsSocket settings sock app
			(Just certfile, Just privatekeyfile) -> do
				let tlssettings = Warp.tlsSettingsChain
					certfile (chainFileOption o) privatekeyfile
				case socketOption o of
					Nothing -> Warp.runTLS tlssettings settings app
					Just socketpath -> 
						withsocket socketpath $ \sock ->
							Warp.runTLSSocket tlssettings settings sock app
			_ -> giveup "You must use both --certfile and --privatekeyfile options to enable HTTPS."
	app = p2pHttpApp mstv
	port = maybe
		(fromIntegral defaultP2PHttpProtocolPort)
		fromIntegral
		(portOption o)
	host = maybe
		(fromString "*") -- both ipv4 and ipv6
		fromString
		(bindOption o)
	withsocket socketpath =
		bracket (opensocket socketpath) Socket.close
	opensocket socketpath = protectedOutput $ do
		sock <- Socket.socket Socket.AF_UNIX Socket.Stream 0
		Socket.bind sock $ Socket.SockAddrUnix socketpath
		Socket.listen sock Socket.maxListenQueue
		return sock

checkSecure :: Options -> IO ()
checkSecure o
#if ! MIN_VERSION_warp(3,4,17)
#warning Building with an old version of the warp library. Recommend upgrading to 3.4.17
	| wideOpenOption o || unauthAppendOnlyOption o || unauthReadOnlyOption o =
		unless (insecureOption o) $ 
			giveup "git-annex is built with too old a version of warp to safely use --wide-open, --unauth-appendonly, or --unauth-appendonly, if the server is located behind front-end HTTP proxy that handles authentication for it (see https://osv.dev/vulnerability/HSEC-2026-0013). Use --insecure to run anyway, at your own risk."
#endif
	| otherwise = return ()

mkGetServerMode :: M.Map Auth P2P.ServerMode -> Options -> GetServerMode
mkGetServerMode _ o _ Nothing
	| wideOpenOption o = ServerMode
		{ serverMode = P2P.ServeReadWrite
		, unauthenticatedLockingAllowed = unauthlock
		, authenticationAllowed = False 
		}
	| unauthAppendOnlyOption o = ServerMode 
		{ serverMode = P2P.ServeAppendOnly
		, unauthenticatedLockingAllowed = unauthlock
		, authenticationAllowed = canauth
		}
	| unauthReadOnlyOption o = ServerMode
		{ serverMode = P2P.ServeReadOnly
		, unauthenticatedLockingAllowed = unauthlock
		, authenticationAllowed = canauth
		}
	| otherwise = CannotServeRequests
  where
	canauth = authEnvOption o || authEnvHttpOption o
	unauthlock = not (unauthNoLockingOption o)
mkGetServerMode authenv o issecure (Just auth) =
	case (issecure, authEnvOption o, authEnvHttpOption o) of
		(Secure, True, _) -> checkauth
		(NotSecure, _, True) -> checkauth
		_ -> noauth
  where
	checkauth = case M.lookup auth authenv of
		Just servermode -> ServerMode 
			{ serverMode = servermode
			, authenticationAllowed = False
			, unauthenticatedLockingAllowed = False
			}
		Nothing -> noauth
	noauth = mkGetServerMode authenv noautho issecure Nothing
	noautho = o { authEnvOption = False, authEnvHttpOption = False }

getAuthEnv :: IO (M.Map Auth P2P.ServerMode)
getAuthEnv = do
	environ <- getEnvironment
	let permmap = M.fromList (mapMaybe parseperms environ)
	return $ M.fromList $
		map (addperms permmap) $
			mapMaybe parseusername environ
  where
	parseperms (k, v) = case deprefix "GIT_ANNEX_P2PHTTP_PERMISSIONS_" k of
		Nothing -> Nothing
		Just username -> case v of
			"readonly" -> Just
				(encodeBS username, P2P.ServeReadOnly)
			"appendonly" -> Just
				(encodeBS username, P2P.ServeAppendOnly)
			_ -> Nothing

	parseusername (k, v) = case deprefix "GIT_ANNEX_P2PHTTP_PASSWORD_" k of
		Nothing -> Nothing
		Just username -> Just $ Auth (encodeBS username) (encodeBS v)

	deprefix prefix s
		| prefix `isPrefixOf` s = Just (drop (length prefix) s)
		| otherwise = Nothing

	addperms permmap auth@(Auth user _) = 
		case M.lookup user permmap of
			Nothing -> (auth, P2P.ServeReadWrite)
			Just perms -> (auth, perms)

mkPerRepoServerStateOpts
	:: JobsCounter
	-> UpdateRepos
	-> Bool
	-> DebugSelector
	-> Options
	-> IO PerRepoServerStateOpts
mkPerRepoServerStateOpts jobscounter updaterepos debugenabled debugselector o = do
	authenv <- getAuthEnv
	lockedfilesqsem <- mkLockedFilesQSem (lockedFilesOption o)
	openlocks <- liftIO $ newTMVarIO mempty
	proxypool <- mkProxyConnectionPool
	checkSecure o
	return $ PerRepoServerStateOpts
		{ cpusOpt = cpusOption o
		, debugenabledOpt = debugenabled
		, debugselectorOpt = debugselector
		, getservermodeOpt = mkGetServerMode authenv o
		, maxactivereposOpt = max 1 $
			fromMaybe (sizeJobsCounter jobscounter * 2) $
				maxActiveReposOption o
		, workerpoolsizeOpt =
			mkWorkerPoolSize (workerPoolSizeOption o) (jobsOption o)
		, proxyconnectionpoolsizeOpt = max 1 $
			fromMaybe 1 $ proxyConnectionsOption o
		, clusterconcurrencyOpt = max 1 $
			fromMaybe 1 $ clusterJobsOption o
		, lockedfilesqsemOpt = lockedfilesqsem
		, openlocksOpt = openlocks
		, proxypoolOpt = proxypool
		, jobscounterOpt = jobscounter
		, updateReposOpt = updaterepos
		}

addIndex :: Options -> (RepoIndexHandle -> IO ()) -> IO ()
addIndex o a = withIndexOption True "--addindex" o a

removeIndex :: Options -> OsPath -> IO ()
removeIndex o p = withIndexOption False "--removeindex" o $ \dbh -> do
	p' <- absPath p
	lookupServedRepoPath dbh p'
		>>= maybe noop (removeServedRepo dbh)

listIndex :: Options -> IO ()
listIndex o = withIndexOption False "--listindex" o $ \dbh -> do
	l <- listServedRepos dbh
	forM_ l $ putStrLn . fromOsPath . repoPath . servedRepo

withIndexOption :: Bool -> String -> Options -> (RepoIndexHandle -> IO a) -> IO a
withIndexOption createdb optname o a = 
	case indexLocationOption o of
		Just dbloc -> withDb createdb (toOsPath dbloc) a
		Nothing -> giveup $ "Provide --indexlocation to use " ++ optname
