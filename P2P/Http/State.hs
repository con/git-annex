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
import Utility.Debug
import Logs.Proxy
import Types.Concurrency
import Types.Messages
import Database.RepoIndex
import qualified Annex.Branch
import qualified Git
import qualified Git.Construct

import Servant
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Control.Concurrent.Async
import Control.Concurrent.STM
import Data.Unique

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
	
	-- The state is made active in the same transaction that gets it
	-- from the LRU, and remains active until the Handler is done.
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
-- The fast path looks up a uuid in the servedRepos, finds it in the
-- activeRepos LRU as well, updates the LRU, and returns the state.
--
-- When it's not in the LRU, a slow path removes the oldest state
-- from the LRU (when it's full), and shuts it down, waiting for
-- anything using it to finish. Then it starts up a new state.
--
-- When it's not in the servedRepos, the other slow path uses updateRepos.
getPerRepoServerState
	:: TMVar P2PHttpServerState
	-> B64UUID ServerSide
	-> (PerRepoServerState -> STM ())
	-- ^ This is run in the same transaction that updates the LRU.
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
		-- Putting the larger map first is more
		-- efficient as M.union traverses the second map.
		let !m = M.union
			(M.fromList (servedRepoAssoc r))
			(servedRepos mst)
		let !mst' = mst { servedRepos = m }
		addst' mst' r

	addst' mst r = case takeLRU (activeRepos mst) (repoPath r) of
		(lru, Just st) -> do
			let !lru' = addLRU lru (repoPath r) st
			putTMVar mstv $ mst { activeRepos = lru' }
			prepareforuse st
			return (Right st)
		(lru, Nothing) -> do
			putTMVar mstv $ mst { activeRepos = lru }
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
		trimlru >>= \case
			Nothing -> noop
			Just (oldrepopath, oldst) -> do
				-- If maxActiveRepos is less than --jobs,
				-- this could block until another request
				-- finished. That's why that configuration
				-- is not allowed.
				perRepoServerStateShutdown oldst
				debug "P2P.Http" $ concat
					[ "Deactivated repository "
					, fromOsPath oldrepopath
					]
		startst r >>= \case
			Just newst -> do
				atomically $ do
					mst <- takeTMVar mstv
					let !lru' = addLRU (activeRepos mst) (repoPath r) newst
					putTMVar mstv $ mst { activeRepos = lru' }
					prepareforuse newst
				debug "P2P.Http" $ concat
					[ "Activated repository "
					, fromOsPath (repoPath r)
					]
				return (Just newst)
			Nothing -> return Nothing
	
	trimlru = atomically $ do
		mst <- takeTMVar mstv
		let (!lru, oldest) = if sizeLRU (activeRepos mst) >= maxActiveRepos mst
			then popLRU (activeRepos mst)
			else (activeRepos mst, Nothing)
		putTMVar mstv $ mst { activeRepos = lru }
		return oldest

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
	
	-- Remove all changed repos from the activeRepos LRU,
	-- and stop their per-repo states. This way, deleted repos
	-- will be forgotten about, and repos that added/changed a UUID
	-- will have their state restarted next time used.
	updatestate changes = do
		oldsts <- atomically $ do
			mst <- takeTMVar mstv
			let !(servedrepos, changedrepos) = 
				applychanges changes (servedRepos mst) S.empty
			let !(lru, oldsts) = removechangedrepos []
				(S.toList changedrepos)
				(activeRepos mst)
			putTMVar mstv $ mst
				{ servedRepos = servedrepos
				, activeRepos = lru
				}
			return oldsts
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

	removechangedrepos sts [] lru = (lru, sts)
	removechangedrepos sts (r:rs) lru =
		case takeLRU lru r of
			(lru', Nothing) ->
				removechangedrepos sts rs lru'
			(lru', Just oldst) ->
				removechangedrepos ((oldst, r):sts) rs lru'

serverShutdownCleanup :: TMVar P2PHttpServerState -> IO ()
serverShutdownCleanup mstv = do
	atomically $ do
		mst <- takeTMVar mstv
		putTMVar mstv mst
		takeTMVar $ updateSem mst
	mst <- atomically $ takeTMVar mstv
	forM_ (listLRU $ activeRepos mst) $ \(_, st) ->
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

data PerRepoServerStateOpts = PerRepoServerStateOpts
	{ cpusOpt :: Maybe Cpus
	, debugenabledOpt :: Bool
	, debugselectorOpt :: DebugSelector
	, getservermodeOpt :: GetServerMode
	, maxactivereposOpt :: Int
	, workerpoolsizeOpt :: WorkerPoolSize
	, proxyconnectionpoolsizeOpt :: ProxyConnectionPoolSize
	, clusterconcurrencyOpt :: ClusterConcurrency
	, lockedfilesqsemOpt :: LockedFilesQSem
	, openlocksOpt :: TMVar (M.Map LockID Locker)
	, proxypoolOpt :: TMVar ProxyConnectionPool
	, jobscounterOpt :: JobsCounter
	, updateReposOpt :: UpdateRepos
	}

verifyPerRepoServerStateOpts :: PerRepoServerStateOpts -> IO ()
verifyPerRepoServerStateOpts opts
	| maxactivereposOpt opts < njobs = giveup $ concat
			[ "The number of active repositories ("
			, show (maxactivereposOpt opts)
			, ") is not allowed to be smaller than the number "
			, "of jobs ("
			, show njobs
			, ")"
			]
	| otherwise = noop
  where
	njobs = sizeJobsCounter (jobscounterOpt opts)

getServedRepo :: OsPath -> Git.Repo -> IO ServedRepo
getServedRepo repopath r = fst <$> getServedRepo' repopath r

-- The returned Git.Repo has been passed through Annex.new.
getServedRepo' :: OsPath -> Git.Repo -> IO (ServedRepo, Git.Repo)
getServedRepo' repopath r = do
	strd <- Annex.new r
	Annex.eval strd $ do
		u <- getUUID
		proxies <- M.lookup u <$> getProxies
		r' <- Annex.gitRepo
		quiesce True
		return
			( ServedRepo
				{ repoPath = repopath
				, repoUUID = u
				, repoProxies = proxies
				}
			, r'
			)

mkP2PHttpServerState :: PerRepoServerStateOpts -> Maybe RepoIndexHandle -> [ServedRepo] -> IO P2PHttpServerState
mkP2PHttpServerState opts h servedrepos = do
	updatesem <- newTMVarIO ()
	return $ P2PHttpServerState
		{ servedRepos = M.fromList $
			concatMap servedRepoAssoc servedrepos
		, activeRepos = emptyLRU
		, maxActiveRepos = maxactivereposOpt opts
		, updateRepos = updateReposOpt opts
		, updateSem = updatesem
		, startPerRepoServerState = mkPerRepoServerState opts
		, repoIndexHandle = h
		}

mkPerRepoServerState
	:: PerRepoServerStateOpts
	-> ServedRepo
	-> IO (Maybe PerRepoServerState)
mkPerRepoServerState opts servedrepo =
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
		Annex.eval (st, rd') $ mkPerRepoServerState' opts servedrepo

mkPerRepoServerState'
	:: PerRepoServerStateOpts
	-> ServedRepo
	-> Annex (Maybe PerRepoServerState)
mkPerRepoServerState' opts servedrepo = do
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
				(mkPerRepoServerState'' opts servedrepo)

mkPerRepoServerState''
	:: PerRepoServerStateOpts
	-> ServedRepo
	-> AnnexWorkerPool
	-> ProxyRunnerMap
	-> Annex PerRepoServerState
mkPerRepoServerState'' opts servedrepo workerpool proxyrunnermap = do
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
		}
	
	asyncservicer <- liftIO $ async $
		servicer reqv active endv

	branchchanges <- liftIO $ newTMVarIO 0
	asynccommitter <- liftIO $ async $
		branchCommitter branchchanges endv
			(handlerequestannex annexstate annexread active)
	
	return $ PerRepoServerState 
		{ acquireP2PConnection = acquireconn reqv annexstate annexread
		, annexWorkerPool = workerpool
		, getServerMode = getservermodeOpt opts
		, openLocks = openlocksOpt opts
		, lockedFilesQSem = lockedfilesqsemOpt opts
		, branchChangesInProgress = branchchanges
		, perRepoServerStateShutdown = endit activev endv asyncservicer asynccommitter annexstate annexread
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
			(atomically (activityStart active))
			(atomically (activityEnd active)) $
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

	endit activev endv asyncservicer asynccommitter annexstate annexread = do
		atomically $ do
			-- Wait for all activity to finish.
			waitinactive activev
			-- Stop processing connection requests.
			putTMVar endv ()
		
		void $ wait asyncservicer
		void $ wait asynccommitter
	
		stopIdleProxyConnectionsFor (repoUUID servedrepo)
			(proxypoolOpt opts) proxyrunnermap
		quiesceAllIdleAnnexWorkers workerpool

		ast <- atomically $ readTMVar annexstate
		void $ tryNonAsync $ Annex.eval (ast, annexread) $
			quiesce False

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
				-- Avoid committing too frequently by
				-- waiting 1 second, then if it's still
				-- idle, commit.
				threadDelaySeconds (SecondsDelay 1)
				whenM (atomically $ checkfor isidle) $
					runcommit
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
	
	runcommit = void $ runner RequestRunner commit
	
	commit = Annex.Branch.commit =<< Annex.Branch.commitMessage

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
