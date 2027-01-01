{- P2P protocol over HTTP, workers
 -
 - https://git-annex.branchable.com/design/p2p_protocol_over_http/
 -
 - Copyright 2024-2026 Joey Hess <id@joeyh.name>
 -
 - Licensed under the GNU AGPL version 3 or higher.
 -}

{-# LANGUAGE BangPatterns #-}
{-# LANGUAGE OverloadedStrings #-}

module P2P.Http.Workers where

import Annex.Common
import qualified Annex
import P2P.Http.Types.State
import Types.WorkerPool
import Annex.WorkerPool
import Annex.Concurrent
import Annex.Action
import Types.Concurrency
import CmdLine.Action (startConcurrency)
import qualified Git
import Utility.Debug

import Control.Concurrent.Async
import Control.Concurrent.STM
import Control.Concurrent.QSem
import qualified Data.Map.Strict as M
import GHC.Conc

serverStages :: UsedStages
serverStages = transferStages

-- This must not use dupState.
mkAnnexWorkerMaker :: Bool -> DebugSelector -> Git.Repo -> IO AnnexWorkerMaker
mkAnnexWorkerMaker debugenabled debugselector r = do
	maker <- Annex.newMaker r
	return $ do
		(st, rd) <- maker
		let rd' = rd 
			{ Annex.debugenabled = debugenabled
			, Annex.debugselector = debugselector
			}
		((), strd) <- Annex.run (st, rd') $ do
			setConcurrency $ ConcurrencyCmdLine $ Concurrent 1
			startConcurrency serverStages noop
		return strd

mkWorkerPoolSize :: Maybe Int -> Maybe Concurrency -> WorkerPoolSize
mkWorkerPoolSize workerpoolsize jobs = WorkerPoolSize $
	case workerpoolsize of
		Just n -> Concurrent $ max 2 n
		Nothing -> case jobs of
			Just (Concurrent n) -> Concurrent $ max 2 n
			Just ConcurrentPerCpu -> ConcurrentPerCpu
			_ -> Concurrent 2

withAnnexWorkerPool
	:: WorkerPoolSize
	-> Maybe Cpus
	-> Bool
	-> DebugSelector
	-> (AnnexWorkerPool -> ProxyRunnerMap -> Annex a)
	-> Annex a
withAnnexWorkerPool (WorkerPoolSize workerpoolsize) cpus debugenabled debugselector a = do
	maybe noop setCpus cpus
	maybe noop (setConcurrency . ConcurrencyCmdLine) (Just workerpoolsize)
	startConcurrency serverStages $
		Annex.getState Annex.workers >>= \case
			Just wpv -> go wpv
			Nothing -> error "internal"
  where
	go wpv = do
		p <- liftIO $ atomically $ readTMVar wpv
		awp <- liftIO $ newTMVarIO p
		maker <- liftIO 
			. mkAnnexWorkerMaker debugenabled debugselector
			=<< Annex.gitRepo
		proxyrunnermap <- liftIO $ newTMVarIO (maker, mempty)
		a awp proxyrunnermap

inAnnexWorker :: JobsCounter -> AnnexWorkerPool -> Annex a -> IO (Either SomeException a)
inAnnexWorker jobscounter poolv annexaction =
	atomically (waitStartWorkerSlot poolv)
		>>= inAnnexWorker' jobscounter poolv annexaction

inAnnexWorker'
	:: JobsCounter
	-> AnnexWorkerPool
	-> Annex a
	-> (AnnexWorker, WorkerStage)
	-> IO (Either SomeException a)
inAnnexWorker' jobscounter poolv annexaction (workerstrd, workerstage) = do
	(aid, (res, workerstrdid)) <- runJob jobscounter $ do
		resv <- newEmptyTMVarIO
		aid <- async $ do
			(res, strd) <- Annex.run workerstrd annexaction
			atomically $ putTMVar resv res
			return strd
		atomically $ do
			pool <- takeTMVar poolv
			let !pool' = addWorkerPool (ActiveWorker aid workerstage) pool
			putTMVar poolv pool'
		
		res <- waitCatch aid >>= \case
			Right strdid -> do
				r <- atomically $ takeTMVar resv
				return (Right r, strdid)
			Left err -> return (Left err, workerstrd)
		return (aid, res)
	
	atomically $ do
		pool <- takeTMVar poolv
		let !pool' = deactivateWorker pool aid workerstrdid
		putTMVar poolv pool'

	return res

mkJobsCounter :: Concurrency -> IO JobsCounter
mkJobsCounter c = do
	numjobs <- max 1 <$> case c of
		Concurrent n -> pure n
		ConcurrentPerCpu -> getNumProcessors
		-- NonConcurrent means the user has not specified,
		-- default to one job per CPU.
		NonConcurrent -> getNumProcessors
	sem <- newQSem numjobs
	running <- newTMVarIO 0
	return $ JobsCounter
		{ jobsCounterSem = sem
		, jobsCounterSize = numjobs
		, jobsCounterRunning = running
		}

runJob :: JobsCounter -> IO a -> IO a
runJob jc = bracket_ get release
  where
	get = do
		waitQSem (jobsCounterSem jc)
		atomically $ do
			n <- takeTMVar (jobsCounterRunning jc)
			let !n' = succ n
			putTMVar (jobsCounterRunning jc) n'

	release = do
		signalQSem (jobsCounterSem jc)
		atomically $ do
			n <- takeTMVar (jobsCounterRunning jc)
			let !n' = pred n
			putTMVar (jobsCounterRunning jc) n'

numJobsRunning :: JobsCounter -> STM Int
numJobsRunning jc = readTMVar (jobsCounterRunning jc)

handleRequestAnnex' :: TMVar Annex.AnnexState -> Annex.AnnexRead -> Annex a -> IO (Either SomeException a)
handleRequestAnnex' stv rd a = do
	ast <- atomically $ readTMVar stv
	let astdup = dupState' ast

	(res, (astdup', _)) <- Annex.run (astdup, rd) $ 
		tryNonAsync a
	
	ast' <- atomically $ takeTMVar stv
	((), (ast'', _)) <- Annex.run (ast', rd) $ mergeState astdup'
	atomically $ putTMVar stv ast''

	return res

getProxyRunner :: ProxyRunnerMap -> ProxyConnectionKey -> IO ProxyRunner
getProxyRunner v k = do
	v'@(maker, m) <- atomically (takeTMVar v)
	case M.lookup k m of
		Just runner -> do
			atomically $ putTMVar v v'
			return runner
		Nothing -> do
			(st, rd) <- maker
				`onException` atomically (putTMVar v v')
			stv <- newTMVarIO st
			let runner = ProxyRunner stv rd
			atomically $ putTMVar v (maker, M.insert k runner m)
			return runner

proxyRunner :: ProxyRunner -> Annex a -> IO (Either SomeException a)
proxyRunner (ProxyRunner stv rd) = handleRequestAnnex' stv rd

quiesceAllIdleAnnexWorkers :: AnnexWorkerPool -> IO ()
quiesceAllIdleAnnexWorkers workerpool = do
	p <- atomically $ do
		p <- takeTMVar workerpool
		putTMVar workerpool p
		return p
	forM_ (spareVals p) $ \workerstrd ->
		tryNonAsync $ Annex.eval workerstrd $
			quiesce True
