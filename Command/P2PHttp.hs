{- git-annex command
 -
 - Copyright 2024-2026 Joey Hess <id@joeyh.name>
 -
 - Licensed under the GNU AGPL version 3 or higher.
 -}

{-# LANGUAGE DataKinds #-}
{-# LANGUAGE TypeOperators #-}
{-# LANGUAGE OverloadedStrings #-}

module Command.P2PHttp where

import Command hiding (jobsOption, cpusOption)
import P2P.Http.Server
import P2P.Http.ServerLog
import P2P.Http.Types.State
import P2P.Http.Types.ServedRepo
import P2P.Http.Url
import P2P.Http.Workers
import qualified P2P.Protocol as P2P
import Database.RepoIndex
import Utility.Env
import Utility.Debug
import Annex.UUID
import Annex.Concurrent
import Types.Concurrency
import qualified Git
import qualified Git.Construct
import qualified Annex
import qualified Utility.RawFilePath as R
import Utility.FileMode

import Servant
import qualified Network.Wai.Handler.Warp as Warp
import qualified Network.Wai.Handler.WarpTLS as Warp
import Network.Socket (PortNumber)
import qualified Network.Socket as Socket
import System.PosixCompat.Files (isSymbolicLink)
import qualified Data.Map as M
import qualified Data.Set as S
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
	, serverlogOption :: Maybe FilePath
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
	<*> optional (strOption
		( long "serverlog" <> metavar paramPath
		<> help "write a server log to a file"
		))

startAnnex :: Options -> Annex ()
startAnnex o
	| null (directoryOption o) = ifM ((/=) NoUUID <$> getUUID)
		( if addIndexOption o
			then addindex
			else case removeIndexOption o of
				Just p -> liftIO $ removeIndex o (toOsPath p)
				Nothing -> runserver
		-- Run in a git repository that is not a git-annex repository.
		, liftIO $ startIO o 
		)
	| otherwise = liftIO $ startIO o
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
		loc <- liftIO $ absPath $ Git.repoPath r
		liftIO $ addIndex o $ \dbh ->
			getServedRepo loc r >>=
				mkServedRepoCache r >>= \case
					Just sr -> recordServedRepo dbh sr
					Nothing -> giveup $ "Unable to stat git config file"

startIO :: Options -> IO ()
startIO o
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
				Just indexloc -> runindex indexloc
		| otherwise = case indexLocationOption o of
			Nothing -> runnoindex
			Just indexloc -> runindex indexloc

	runnoindex = run (findServedRepos o) (updateReposDirs o) Nothing
	
	runindex indexloc = withDb (toOsPath indexloc) $ \dbh ->
		run
			indexedServedRepos 
			(updateReposIndex dbh (map toOsPath (directoryOption o)))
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
disableSlowlorisPrevention = Warp.setTimeout maxBound

runServer :: Options -> P2PHttpServerState -> IO ()
runServer o mst = do
	mstv <- newTMVarIO mst
	go mstv `finally` serverShutdownCleanup mstv
  where
	go mstv = do
		logger <- mkServerLogger (toOsPath <$> serverlogOption o)
		let settings = Warp.setPort port $
			Warp.setHost host $
			Warp.setLogger logger $
			disableSlowlorisPrevention $
			Warp.defaultSettings
		let app = p2pHttpApp mstv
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

singleServedRepo :: Git.Repo -> IO ServedRepo
singleServedRepo repo = getServedRepo (Git.repoPath repo) repo

-- Use only repos that are listed in the index.
-- They are not listed here, instead will be loaded on demand.
indexedServedRepos :: IO [ServedRepo]
indexedServedRepos = return []

-- Scan the directories for new/changed/deleted repositories,
-- update the index, and return an UpdateResult.
updateReposIndex
	:: RepoIndexHandle
	-> [OsPath]
	-> M.Map UUID ServedRepo
	-- ^ This is not used, because when indexedServedRepos was used,
	-- the servedRepos map does not contain every ServedRepo that
	-- is in the index.
	-> IO UpdateResult
updateReposIndex _ [] _ = return $ UpdateResult []
updateReposIndex indexhandle dirs _ = do
	undefined -- XXX

-- Scan the directories for new/changed/deleted repositories, update
-- the index, and return an UpdateResult.
addDirectoryIndex :: RepoIndexHandle -> OsPath -> IO ()
addDirectoryIndex indexhandle dir = void $
	updateReposIndex indexhandle [dir] mempty

findServedRepos :: Options -> IO [ServedRepo]
findServedRepos o = do
	files <- concat
		<$> mapM (dirContents . toOsPath) (directoryOption o)
	concat <$> mapM go files
  where
	go f = Git.Construct.checkForRepo f >>= \case
		Just loc -> do
			sr <- getServedRepo f (Git.Construct.newFrom loc)
			return [sr]
		Nothing -> 
			-- Avoid following symlinks, both to avoid
			-- cycles and in case there is an unexpected
			-- symlink to some other directory we are not
			-- supposed to serve.
			ifM (isSymbolicLink <$> R.getSymbolicLinkStatus (fromOsPath f))
				( return []
				-- Ignore any errors getting the contents of a
				-- subdirectory.
				, catchNonAsync
					(concat <$> (mapM go =<< dirContents f))
					(const (return []))
				)

noUpdateRepos :: UpdateRepos
noUpdateRepos _ = return (UpdateResult [])

updateReposDirs :: Options -> UpdateRepos
updateReposDirs o m = go M.empty <$> findServedRepos o
  where
	go m' [] =
		let s = S.fromList $ M.toList m
		    s' = S.fromList $ M.toList m'
		    added = map (uncurry AddedRepo)
			(S.toList $ S.difference s' s)
		    removed = map (uncurry RemovedRepo)
			(S.toList $ S.difference s s')
		in UpdateResult $ removed ++ added
	go m' (servedrepo:rest) =
		let m'' = foldl (\n u -> M.insert u servedrepo n) m'
			(servedRepoUUIDs servedrepo)
		in go m'' rest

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
	let opts = PerRepoServerStateOpts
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
	verifyPerRepoServerStateOpts opts
	return opts

addIndex :: Options -> (RepoIndexHandle -> IO ()) -> IO ()
addIndex o a = case indexLocationOption o of
	Nothing -> giveup "Provide a --indexlocation to use --addindex"
	Just dbloc -> withDb (toOsPath dbloc) a

removeIndex :: Options -> OsPath -> IO ()
removeIndex o p = case indexLocationOption o of
	Nothing -> giveup "Provide a --indexlocation to use --removeindex"
	Just dbloc -> withDb (toOsPath dbloc) $ \dbh -> do
		p' <- absPath p
		lookupServedRepoPath dbh p'
			>>= maybe noop (removeServedRepo dbh)
