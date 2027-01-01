{- P2P protocol over HTTP, server state
 -
 - https://git-annex.branchable.com/design/p2p_protocol_over_http/
 -
 - Copyright 2024-2026 Joey Hess <id@joeyh.name>
 -
 - Licensed under the GNU AGPL version 3 or higher.
 -}

{-# LANGUAGE BangPatterns #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE CPP #-}

module P2P.Http.State where

import Annex.Common
import qualified Annex
import P2P.Http.Types
import P2P.Http.Types.State
import P2P.Http.Types.ServedRepo
import P2P.Http.Connection
import P2P.Http.Workers
import qualified P2P.Protocol as P2P
import qualified P2P.IO as P2P
import P2P.IO
import Annex.UUID
import Annex.BranchState
import Annex.Concurrent
import Annex.Action
import Utility.LRU
import Utility.ThreadScheduler
import Types.Messages
import Database.RepoIndex
import qualified Annex.Branch
import qualified Git.Construct

import Servant
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Control.Concurrent.Async
import Control.Concurrent.STM
import Data.Unique
#ifndef mingw32_HOST_OS
import qualified System.Posix.Signals as Signal
#endif

withPerRepoServerState
	:: TMVar P2PHttpServerState
	-> B64UUID ServerSide
	-> IsSecure
	-> Maybe Auth
	-> ActionClass
	-> (PerRepoServerState -> P2P.ServerMode -> Handler a)
	-> Handler a
withPerRepoServerState mstv su sec auth actionclass =
	withPerRepoServerState' mstv su 
		(checkAuthActionClass sec auth actionclass)

withPerRepoServerState'
	:: TMVar P2PHttpServerState
	-> B64UUID ServerSide
	-> (PerRepoServerState -> Either ServerError P2P.ServerMode)
	-> (PerRepoServerState -> P2P.ServerMode -> Handler a)
	-> Handler a
withPerRepoServerState' mstv su selectmode cont =
	liftIO (getPerRepoServerState mstv su start) >>= \case
		Just repost -> go repost
			`finally` liftIO (atomically (done repost))
		Nothing -> throwError err404
  where
	go repost = case selectmode repost of
		Right servermode -> cont repost servermode
		Left servererror -> throwError servererror
	
	-- The state is made active in the same transaction that puts
	-- it in activeRepos, and remains active until the Handler is done.
	--
	-- Note that starting a P2P connection, or running an Annex action
	-- also update the activity indicator (and so activity can continue
	-- after the Handler).
	--
	-- The purpose of indicating activity so early here is to avoid a
	-- race where the state is shutdown before the Handler starts 
	-- to use it.
	start = activityStart . activityIndicator
	done = activityEnd . activityIndicator

-- This has a fast path and a two slow paths. The slow paths avoid
-- blocking the fast path for long, and only one slow path can run at
-- a time.
--
-- The fast path looks up a uuid in the servedRepos, and if it's in
-- the activeRepos map, simply returns its state. If it's in the
-- warmRepos LRU, it's moved to activeRepos.
--
-- When it's not in activeRepos or warmRepos, a slow path waits if
-- necessary for one of the active repositories to become idle, 
-- so it can be shut down. Then it starts up a new state.
--
-- When it's not in the servedRepos, the other slow path uses updateRepos.
getPerRepoServerState
	:: TMVar P2PHttpServerState
	-> B64UUID ServerSide
	-> (PerRepoServerState -> STM ())
	-- ^ This is run in the same transaction that updates activeRepos.
	-> IO (Maybe PerRepoServerState)
getPerRepoServerState mstv su prepareforuse = go update
  where
	u = fromB64UUID su

	go updateaction = 
		findst >>= \case
			(Just (Right st), _) -> return (Just st)
			(Just (Left _), _) -> start
			(Nothing, h) ->
				finddb h >>= \case
					Just r -> addst r >>= \case
						Right st -> return (Just st)
						Left _ -> start
					Nothing -> updateaction

	finddb (Just h) = lookupServedRepoUUID h u
	finddb Nothing = return Nothing

	findst = atomically $ do
		mst <- takeTMVar mstv
		case M.lookup u (servedRepos mst) of
			Just r -> do
				res <- addst' mst r
				return (Just res, repoIndexHandle mst)
			Nothing -> do
				putTMVar mstv mst
				return (Nothing, repoIndexHandle mst)

	addst r = atomically $ do
		mst <- takeTMVar mstv
		let !m = M.union
			(M.fromList (servedRepoAssoc r))
			(servedRepos mst)
		let !mst' = mst { servedRepos = m }
		addst' mst' r

	addst' mst r = case M.lookup (repoPath r) (activeRepos mst) of
		Just st -> do
			putTMVar mstv mst
			prepareforuse st
			return (Right st)
		Nothing -> case takeLRU (warmRepos mst) (repoPath r) of
			(!warm, Just st) -> do
				let !active = M.insert (repoPath r) st
					(activeRepos mst)
				putTMVar mstv $ mst
					{ activeRepos = active
					, warmRepos = warm
					}
				prepareforuse st
				return (Right st)
			(!warm, Nothing) -> do
				putTMVar mstv $ mst { warmRepos = warm }
				return (Left r)

	start = serializeupdates $ \mst -> do
		-- Check again in case we blocked while another thread
		-- started the same repo.
		findst >>= \case
			(Just (Right st), _) -> return (Just st)
			(Just (Left r), _) -> start' r
				(startPerRepoServerState mst)
			(Nothing, _) -> return Nothing
	
	start' r startst = do
		trim >>= \case
			Nothing -> noop
			Just (oldrepopath, oldst) -> do
				perRepoServerStateShutdown oldst
				debug "P2P.Http" $ concat
					[ "Deactivated repository "
					, fromOsPath oldrepopath
					]
		startst r >>= \case
			Just newst -> do
				atomically $ do
					mst <- takeTMVar mstv
					let !active = M.insert (repoPath r)
						newst (activeRepos mst)
					putTMVar mstv $ mst
						{ activeRepos = active }
					prepareforuse newst
				debug "P2P.Http" $ concat
					[ "Activated repository "
					, fromOsPath (repoPath r)
					]
				return (Just newst)
			Nothing -> return Nothing
	
	trim = atomically $ do
		mst <- takeTMVar mstv
		let n = M.size (activeRepos mst) + sizeLRU (warmRepos mst)
		if n < maxActiveRepos mst
			then do
				putTMVar mstv mst
				return Nothing
			else case popLRU (warmRepos mst) of
				-- When all repos are active, wait
				-- for one of them to go idle
				-- and add itself to warmRepos.
				(_, Nothing) -> retry
				(!warm, Just oldest) -> do
					putTMVar mstv $ mst
						{ warmRepos = warm }
					return (Just oldest)

	serializeupdates = bracket startupdate endupdate

	startupdate = atomically $ do
		mst <- takeTMVar mstv
		putTMVar mstv mst
		takeTMVar (updateSem mst)
		return mst

	endupdate mst = atomically $
		putTMVar (updateSem mst) ()
	
	update = do
		res <- serializeupdates $ \mst -> do
			-- Check again in case we blocked while another
			-- update added the same repo.
			findst >>= \case
				(Just (Right st), _) ->
					return (Right (Just st))
				(Just (Left r), _) ->
					Right <$> start' r
						(startPerRepoServerState mst)
				(Nothing, _) -> 
					Left <$> update'
						(servedRepos mst)
						(updateRepos mst)
		case res of
			Right (Just st) -> return (Just st)
			Right Nothing -> return Nothing
			Left True -> go (return Nothing)
			Left False -> return Nothing
	
	update' servedrepos updaterepos = do
		debug "P2P.Http" "Rescanning repositories."
		UpdateResult changes <- updaterepos servedrepos
		if null changes
			then return False
			else do
				updatestate changes
				return True
	
	-- Remove all changed repos from the server state,
	-- and stop their per-repo states. This way, deleted repos
	-- will be forgotten about, and repos that added/changed a UUID
	-- will have their state restarted next time used.
	updatestate changes = do
		oldsts <- atomically $ do
			mst <- takeTMVar mstv
			let !(servedrepos, changedrepos) = 
				applychanges changes (servedRepos mst) S.empty
			let !(active, oldsts) = removechangedreposmap []
				(S.toList changedrepos)
				(activeRepos mst)
			let !(warm, oldsts') = removechangedreposlru []
				(S.toList changedrepos)
				(warmRepos mst)
			putTMVar mstv $ mst
				{ servedRepos = servedrepos
				, activeRepos = active
				, warmRepos = warm
				}
			return (oldsts ++ oldsts')
		forM_ oldsts $ \(oldst, oldr) -> do
			debug "P2P.Http" $ concat
				[ "Rescan found a change to repository "
				, fromOsPath oldr
				]
			-- If a changed repo is still in use, avoid
			-- blocking waiting for shutdown. This does mean
			-- that more than maxActiveRepos can be active,
			-- but only when a repostory changed or was
			-- deleted -- which is unlikely to happen to
			-- large numbers of repositories at once.
			void $ async $
				perRepoServerStateShutdown oldst

	applychanges [] m s = (m, s)
	applychanges (AddedRepo u' sr:cs) m s = 
		applychanges cs (M.insert u' sr m) (S.insert (repoPath sr) s)
	applychanges (RemovedRepo u' p:cs) m s =
		applychanges cs (M.delete u' m) (S.insert p s)
	
	removechangedreposmap sts [] m = (m, sts)
	removechangedreposmap sts (r:rs) m =
		case M.lookup r m of
			Nothing -> removechangedreposmap sts rs m
			Just oldst -> removechangedreposmap ((oldst, r):sts) rs
				(M.delete r m)

	removechangedreposlru sts [] lru = (lru, sts)
	removechangedreposlru sts (r:rs) lru =
		case takeLRU lru r of
			(lru', Nothing) ->
				removechangedreposlru sts rs lru'
			(lru', Just oldst) ->
				removechangedreposlru ((oldst, r):sts) rs lru'

serverShutdownCleanup :: TMVar P2PHttpServerState -> IO ()
serverShutdownCleanup mstv = do
	atomically $ do
		mst <- takeTMVar mstv
		putTMVar mstv mst
		takeTMVar $ updateSem mst
	mst <- atomically $ takeTMVar mstv
	forM_ (M.elems $ activeRepos mst)
		perRepoServerStateShutdown
	forM_ (listLRU $ warmRepos mst) $ \(_, st) ->
		perRepoServerStateShutdown st

proxyClientNetProto :: P2PConnectionPair -> P2P.Proto a -> IO (Either P2P.ProtoFailure a)
proxyClientNetProto conn = runNetProto
	(clientRunState conn) (clientP2PConnection conn)

consumeLockedFilesQSem :: PerRepoServerState -> IO Bool
consumeLockedFilesQSem st = atomically $ do
	n <- takeTMVar (lockedFilesQSem st)
	if n < 1
		then do
			putTMVar (lockedFilesQSem st) n
			return False
		else do
			let !n' = pred n
			putTMVar (lockedFilesQSem st) n'
			return True

releaseLockedFilesQSem :: PerRepoServerState -> IO ()
releaseLockedFilesQSem st = atomically $ do
	n <- takeTMVar (lockedFilesQSem st)
	let !n' = succ n
	putTMVar (lockedFilesQSem st) n'

mkP2PHttpServerState :: ServerOpts -> Maybe RepoIndexHandle -> [ServedRepo] -> IO (TMVar P2PHttpServerState)
mkP2PHttpServerState opts h servedrepos = do
	updatesem <- newTMVarIO ()
	stv <- newEmptyTMVarIO
	let st = P2PHttpServerState
		{ servedRepos = M.fromList $
			concatMap servedRepoAssoc servedrepos
		, activeRepos = mempty
		, warmRepos = emptyLRU
		, maxActiveRepos = maxactivereposOpt opts
		, updateRepos = updateReposOpt opts
		, updateSem = updatesem
		, startPerRepoServerState = mkPerRepoServerState opts stv
		, repoIndexHandle = h
		, serverOpts = opts
		}
	atomically $ putTMVar stv st
	return stv

mkPerRepoServerState
	:: ServerOpts
	-> TMVar P2PHttpServerState
	-> ServedRepo
	-> IO (Maybe PerRepoServerState)
mkPerRepoServerState opts serverstv servedrepo =
	Git.Construct.checkForRepo (repoPath servedrepo)
		>>= maybe (return Nothing) go
  where
	go loc = do
		let r = Git.Construct.newFrom loc
		(st, rd) <- Annex.new r
		let rd' = rd 
			{ Annex.debugenabled = debugenabledOpt opts
			, Annex.debugselector = debugselectorOpt opts
			}
		Annex.eval (st, rd') $ mkPerRepoServerState' opts serverstv servedrepo

mkPerRepoServerState'
	:: ServerOpts
	-> TMVar P2PHttpServerState
	-> ServedRepo
	-> Annex (Maybe PerRepoServerState)
mkPerRepoServerState' opts serverstv servedrepo = do
	Annex.setOutput QuietOutput
	u <- getUUID
	if u == NoUUID
		then return Nothing
		else Just
			<$> withAnnexWorkerPool
				(workerpoolsizeOpt opts)
				(cpusOpt opts)
				(debugenabledOpt opts)
				(debugselectorOpt opts)
				(mkPerRepoServerState'' opts serverstv servedrepo)

mkPerRepoServerState''
	:: ServerOpts
	-> TMVar P2PHttpServerState
	-> ServedRepo
	-> AnnexWorkerPool
	-> ProxyRunnerMap
	-> Annex PerRepoServerState
mkPerRepoServerState'' opts serverstv servedrepo workerpool proxyrunnermap = do
	enableInteractiveBranchAccess
	annexstate <- liftIO . newTMVarIO =<< dupState
	annexread <- Annex.getRead id

	reqv <- liftIO newEmptyTMVarIO
	endv <- liftIO newEmptyTMVarIO
	activev <- liftIO $ newTMVarIO (0 :: Int)
	let active = ActivityIndicator
		{ activityStart = do
			n <- takeTMVar activev
			let !n' = succ n
			putTMVar activev n'
		, activityEnd = do
			n <- takeTMVar activev
			let !n' = pred n
			putTMVar activev n'
			when (n' == 0)
				idle
		}

	asyncservicer <- liftIO $ async $
		servicer reqv active endv

	branchchanges <- liftIO $ newTMVarIO 0
	committerendv <- liftIO newEmptyTMVarIO
	asynccommitter <- liftIO $ async $
		branchCommitter branchchanges committerendv
			(handlerequestannex annexstate annexread active)
	
	return $ PerRepoServerState 
		{ acquireP2PConnection = acquireconn reqv annexstate annexread
		, annexWorkerPool = workerpool
		, getServerMode = getservermodeOpt opts
		, openLocks = openlocksOpt opts
		, lockedFilesQSem = lockedfilesqsemOpt opts
		, branchChangesInProgress = branchchanges
		, perRepoServerStateShutdown = endit activev endv asyncservicer asynccommitter committerendv annexstate annexread
		, handleRequestAnnex = handlerequestannex annexstate annexread active
		, activityIndicator = active
		}
  where
	acquireconn reqv annexstate annexread runnertype connparams = do
		ready <- newEmptyTMVarIO
		respvar <- newEmptyTMVarIO
		atomically $ putTMVar reqv (runnertype, annexstate, annexread, connparams, ready, respvar)
		() <- atomically $ takeTMVar ready
		atomically $ takeTMVar respvar

	servicer reqv active endv = do
		reqrel <- liftIO $
			atomically $ 
				(Right <$> takeTMVar reqv)
					`orElse` 
				(Left <$> readTMVar endv)
		case reqrel of
			Right (runnertype, annexstate, annexread, connparams, ready, respvar) -> do
				servicereq runnertype annexstate annexread active connparams ready
					>>= atomically . putTMVar respvar
				servicer reqv active endv
			Left () -> return ()
	
	servicereq runnertype annexstate annexread active connparams ready
		| connectionServerUUID connparams == repoUUID servedrepo =
			localConnection active' connparams runner ready
		| otherwise = do
			proxykey <- mkProxyConnectionKey (repoUUID servedrepo) connparams
				. Just <$> newUnique
			atomically (getProxyConnectionPool (proxypoolOpt opts) proxykey) >>= \case
				Just (proxykey', conn) -> do
					proxyrunner <- getProxyRunner
						proxyrunnermap proxykey'
					proxyConnection
						(proxyconnectionpoolsizeOpt opts)
						active' connparams proxyrunner
						(proxypoolOpt opts)
						proxyrunnermap
						conn ready
				Nothing -> openProxyConnection
						(repoProxies servedrepo)
						proxyrunnermap
						(proxypoolOpt opts)
						(proxyconnectionpoolsizeOpt opts)
						(clusterconcurrencyOpt opts)
						proxykey active'
						connparams ready
	  where
		(runner, active') = case runnertype of
			WorkerPoolRunner ->
				( inAnnexWorker (jobscounterOpt opts) workerpool
				, active
				)
			RequestRunner ->
				( handleRequestAnnex' annexstate annexread
				, active
				)
			LockRunner ->
				( handleRequestAnnex' annexstate annexread
				, noactivityindication
				)
		noactivityindication = ActivityIndicator noop noop

	handlerequestannex _ _ active WorkerPoolRunner a = 
		bracket_
			(debug "P2P.Http" "handlerequestannex pre start" >> atomically (activityStart active) >> debug "P2P.Http" "handlerequestannex start")
			(atomically (activityEnd active) >> debug "P2P.Http" "handlerequestannex end") $
			(inAnnexWorker (jobscounterOpt opts) workerpool a)
	handlerequestannex annexstate annexread active RequestRunner a =
		bracket_
			(atomically (activityStart active))
			(atomically (activityEnd active))
			(handleRequestAnnex' annexstate annexread a)
	-- Locks persist even after perRepoServerStateShutdown, 
	-- so do not indicate activity when running them.
	handlerequestannex annexstate annexread _ LockRunner a = 
		handleRequestAnnex' annexstate annexread a
	
	waitinactive activev = do
		n <- takeTMVar activev
		when (n > 0) $ do
			putTMVar activev n
			retry

	endit activev endv asyncservicer asynccommitter committerendv annexstate annexread = do
		-- Wait for the committer to shut down.
		atomically $ putTMVar committerendv ()
		void $ wait asynccommitter
		
		atomically $ do
			-- Wait for all activity to finish.
			waitinactive activev
			-- Stop processing connection requests.
			putTMVar endv ()
		
		void $ wait asyncservicer
		
		stopIdleProxyConnectionsFor (repoUUID servedrepo)
			(proxypoolOpt opts) proxyrunnermap
		quiesceAllIdleAnnexWorkers workerpool

		ast <- atomically $ readTMVar annexstate
		void $ tryNonAsync $ Annex.eval (ast, annexread) $ do
			-- Commit anything that has been recorded to the
			-- git-annex branch since the committer thread
			-- was shut down.
			Annex.Branch.commit =<< Annex.Branch.commitMessage

			quiesce False

	idle = do
		serverst <- takeTMVar serverstv
		let k = repoPath servedrepo
		case M.lookup k (activeRepos serverst) of
			Just this -> do
				let !active = M.delete k (activeRepos serverst)
				let !warm = addLRU (warmRepos serverst) k this
				putTMVar serverstv $ serverst
					{ activeRepos = active
					, warmRepos = warm
					}
			Nothing -> putTMVar serverstv serverst

mkServerRunState :: ConnectionParams -> IO RunState
mkServerRunState connparams = do
	prototvar <- newTVarIO $ connectionProtocolVersion connparams
	mkRunState $ const $ Serving 
		(connectionClientUUID connparams)
		Nothing
		prototvar
	
mkClientRunState :: ConnectionParams -> IO RunState
mkClientRunState connparams = do
	prototvar <- newTVarIO $ connectionProtocolVersion connparams
	mkRunState $ const $ Client prototvar

-- Use when running an action which may journal git-annex branch changes.
-- This arranges for the journalled changes to be committed to the branch
-- in a timely fashion, so that eg, soon after one client has sent a file,
-- another client can pull the branch and see that the file is present in
-- the server.
changesBranch :: PerRepoServerState -> Handler t -> Handler t
changesBranch st = bracket_ (send succ) (send pred)
  where
	send f = liftIO $ atomically $ do
		n <- takeTMVar (branchChangesInProgress st)
		let !n' = f n
		putTMVar (branchChangesInProgress st) n'

branchCommitter
	:: TMVar Integer
	-> TMVar ()
	-> (AnnexActionRunner -> Annex () -> IO (Either SomeException ()))
	-> IO ()
branchCommitter branchchangesinprogress endv runner = committer
  where
	committer =
		-- Wait for a change to arrive that needs to be committed.
		-- Then wait for changes to stop.
		waitchangingorend $
			waitidleorend $ do
				waitcommit
				committer

	ischanging = (> 0)

	isidle = (== 0)

	waitchangingorend = waitorend ischanging
	
	waitidleorend = waitorend isidle
	
	waitorend p cont = atomically (waitorend' p) >>= \case
		Right () -> cont
		Left () -> return ()
	
	waitorend' p = 
		(Right <$> waitfor p)
			`orElse`
		(Left <$> readTMVar endv)
	
	waitfor p = unlessM (checkfor p) retry

	checkfor p = p <$> readTMVar branchchangesinprogress

	waitcommit = void $ runner RequestRunner $ do
		-- Avoid committing too frequently by
		-- waiting 1 second, then if it's still
		-- idle, commit.
		liftIO $ threadDelaySeconds (SecondsDelay 1)
		whenM (liftIO $ atomically $ checkfor isidle) $
			Annex.Branch.commit =<< Annex.Branch.commitMessage

withP2PConnection
	:: APIVersion v
	=> v
	-> AnnexActionRunner
	-> B64UUID ClientSide
	-> B64UUID ServerSide
	-> [B64UUID Bypass]
	-> (ConnectionParams -> ConnectionParams)
	-> PerRepoServerState
	-> P2P.ServerMode
	-> (P2PConnectionPair -> Handler (Either ProtoFailure a))
	-> Handler a
withP2PConnection apiver runner cu su bypass fconnparams st servermode connaction =
	withP2PConnection' apiver runner cu su bypass fconnparams st servermode connaction'
  where
	connaction' conn = connaction conn >>= \case
		Right v -> return v
		Left err -> throwError $
			err500 { errBody = encodeBL (describeProtoFailure err) }

withP2PConnection'
	:: APIVersion v
	=> v
	-> AnnexActionRunner
	-> B64UUID ClientSide
	-> B64UUID ServerSide
	-> [B64UUID Bypass]
	-> (ConnectionParams -> ConnectionParams)
	-> PerRepoServerState
	-> P2P.ServerMode
	-> (P2PConnectionPair -> Handler a)
	-> Handler a
withP2PConnection' apiver runner cu su bypass fconnparams st servermode connaction = do
	conn <- getP2PConnection apiver runner cu su bypass fconnparams st servermode
	connaction conn
		`finally` liftIO (releaseP2PConnection conn)

getP2PConnection
	:: APIVersion v
	=> v
	-> AnnexActionRunner
	-> B64UUID ClientSide
	-> B64UUID ServerSide
	-> [B64UUID Bypass]
	-> (ConnectionParams -> ConnectionParams)
	-> PerRepoServerState
	-> P2P.ServerMode
	-> Handler P2PConnectionPair
getP2PConnection apiver runner cu su bypass fconnparams st servermode =
	liftIO (acquireP2PConnection st runner cp) >>= \case
		Left (ConnectionFailed err) -> 
			throwError err502 { errBody = encodeBL err }
		Left TooManyConnections ->
			throwError err503
		Right v -> return v
  where
	cp = fconnparams $ ConnectionParams
		{ connectionProtocolVersion = protocolVersion apiver
		, connectionServerUUID = fromB64UUID su
		, connectionClientUUID = fromB64UUID cu
		, connectionBypass = map fromB64UUID bypass
		, connectionServerMode = servermode
		, connectionWaitVar = True
		}

checkAuthActionClass
	:: IsSecure
	-> Maybe Auth
	-> ActionClass
	-> PerRepoServerState
	-> Either ServerError P2P.ServerMode
checkAuthActionClass sec auth actionclass st = case (sm, actionclass) of
	(ServerMode { serverMode = P2P.ServeReadWrite }, _) ->
		Right P2P.ServeReadWrite
	(ServerMode { unauthenticatedLockingAllowed = True }, LockAction) ->
		Right P2P.ServeReadOnly
	(ServerMode { serverMode = P2P.ServeAppendOnly }, RemoveAction) -> 
		Left $ forbiddenWithoutAuth sm
	(ServerMode { serverMode = P2P.ServeAppendOnly }, _) ->
		Right P2P.ServeAppendOnly
	(ServerMode { serverMode = P2P.ServeReadOnly }, ReadAction) ->
		Right P2P.ServeReadOnly
	(ServerMode { serverMode = P2P.ServeReadOnly }, _) -> 
		Left $ forbiddenWithoutAuth sm
	(CannotServeRequests, _) -> 
		Left basicAuthRequired
  where
	sm = getServerMode st sec auth

forbiddenAction :: ServerError
forbiddenAction = err403

basicAuthRequired :: ServerError
basicAuthRequired = err401 { errHeaders = [(h, v)] }
  where
	h = "WWW-Authenticate"
	v = "Basic realm=\"git-annex\", charset=\"UTF-8\""

forbiddenWithoutAuth :: ServerMode -> ServerError
forbiddenWithoutAuth sm
	| authenticationAllowed sm = basicAuthRequired
	| otherwise = forbiddenAction

serverStatus :: TMVar P2PHttpServerState -> IO String
serverStatus stv = do
	st <- atomically $ readTMVar stv
	jobsrunning <- atomically $
		numJobsRunning $ jobscounterOpt (serverOpts st)
	return $ unwords
		[ "server status:"
		, "activerepositories=" ++ show (M.size (activeRepos st))
		, "jobs=" ++ show jobsrunning
		]

serverStatusReporting :: TMVar P2PHttpServerState -> IO ()
serverStatusReporting stv = do
#ifndef mingw32_HOST_OS
	void $ Signal.installHandler Signal.sigUSR1
		(Signal.Catch $ hPutStrLn stderr =<< serverStatus stv)
		Nothing
#endif
	st <- atomically $ readTMVar stv
	when (debugenabledOpt (serverOpts st)) $
		void $ async $ forever $ do
			threadDelaySeconds (SecondsDelay (60*10))
			debug "P2P.Http" =<< serverStatus stv

