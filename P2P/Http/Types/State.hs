{- P2P protocol over HTTP, server state
 -
 - Copyright 2024-2027 Joey Hess <id@joeyh.name>
 -
 - Licensed under the GNU AGPL version 3 or higher.
 -}

{-# LANGUAGE RankNTypes #-}

module P2P.Http.Types.State where

import Annex.Common
import qualified Annex
import P2P.Http.Types
import P2P.Http.Types.ServedRepo
import Types.WorkerPool
import Types.Concurrency
import P2P.IO
import P2P.Proxy
import qualified P2P.Protocol as P2P
import qualified P2P.Proxy as Proxy
import Utility.LRU
import Utility.Debug
import Database.RepoIndex

import Servant (IsSecure)
import qualified Data.Map.Strict as M
import Control.Concurrent.Async
import Control.Concurrent.STM
import Control.Concurrent.QSem
import Data.Unique

data P2PHttpServerState = P2PHttpServerState
	{ servedRepos :: M.Map UUID ServedRepo
	, activeRepos :: M.Map OsPath PerRepoServerState
	, warmRepos :: LRU OsPath PerRepoServerState
	, maxActiveRepos :: Int
	, updateRepos :: UpdateRepos
	, updateSem :: TMVar ()
	, startPerRepoServerState :: ServedRepo -> IO (Maybe PerRepoServerState)
	, repoIndexHandle :: Maybe RepoIndexHandle
	, serverOpts :: ServerOpts
	}

data PerRepoServerState = PerRepoServerState
	{ acquireP2PConnection :: AcquireP2PConnection
	, annexWorkerPool :: AnnexWorkerPool
	, getServerMode :: GetServerMode
	, openLocks :: TMVar (M.Map LockID Locker)
	, lockedFilesQSem :: LockedFilesQSem
	, branchChangesInProgress :: TMVar Integer
	, perRepoServerStateShutdown :: IO ()
	, handleRequestAnnex :: forall a. AnnexActionRunner -> Annex a -> IO (Either SomeException a)
	, activityIndicator :: ActivityIndicator
	}

data ServerOpts = ServerOpts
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

data JobsCounter = JobsCounter
	{ jobsCounterSem :: QSem
	, jobsCounterSize :: Int
	, jobsCounterRunning :: TMVar Int
	-- ^ A counter that shadows the QSem. Only used for reporting
	-- status; not updated atomically with the QSem.
	}

type ClusterConcurrency = Int

newtype WorkerPoolSize = WorkerPoolSize Concurrency

type AnnexWorker = (Annex.AnnexState, Annex.AnnexRead)

type AnnexWorkerPool = TMVar (WorkerPool AnnexWorker)

type GetServerMode = IsSecure -> Maybe Auth -> ServerMode

type LockedFilesQSem = TMVar Integer

mkLockedFilesQSem :: Maybe Integer -> IO LockedFilesQSem
mkLockedFilesQSem = newTMVarIO . fromMaybe 100

data ServerMode
	= ServerMode
		{ serverMode :: P2P.ServerMode
		, unauthenticatedLockingAllowed :: Bool
		, authenticationAllowed :: Bool
		}
	| CannotServeRequests

data ActionClass = ReadAction | WriteAction | RemoveAction | LockAction
	deriving (Eq)

data ConnectionParams = ConnectionParams
	{ connectionProtocolVersion :: P2P.ProtocolVersion
	, connectionServerUUID :: UUID
	, connectionClientUUID :: UUID
	, connectionBypass :: [UUID]
	, connectionServerMode :: P2P.ServerMode
	, connectionWaitVar :: Bool
	}
	deriving (Show, Eq, Ord)

data ConnectionProblem
	= ConnectionFailed String
	| TooManyConnections
	deriving (Show, Eq)

type AcquireP2PConnection
	= AnnexActionRunner
	-> ConnectionParams
	-> IO (Either ConnectionProblem P2PConnectionPair)

data P2PConnectionPair = P2PConnectionPair
	{ clientRunState :: RunState
	, clientP2PConnection :: P2PConnection
	, serverP2PConnection :: P2PConnection
	, releaseP2PConnection :: IO ()
	-- ^ Releases a P2P connection, which can be reused for other
	-- requests.
	, closeP2PConnection :: IO ()
	-- ^ Closes a P2P connection, which is in a state where it is no
	-- longer usable.
	}

data Locker = Locker
	{ lockerThread :: Async ()
	, lockerVar :: TMVar Bool
	-- ^ Left empty until the thread has taken the lock
	-- (or failed to do so), then True while the lock is held,
	-- and setting to False causes the lock to be released.
	, lockerTimeoutDisable :: TMVar ()
	-- ^ Until this is filled, the lock will be subject to timeout.
	-- Once filled the lock will remain held until explicitly dropped.
	}

data AnnexActionRunner
	-- Number of concurrent Annex actions is bounded by the size of the 
	-- worker pool, and the PerRepoServerState cannot shut down while
	-- the action is running.
	= WorkerPoolRunner
	-- When using this, must enforce bounds first. Typically used in
	-- conjunction with a WorkerPoolRunner.
	| RequestRunner
	-- Used for locking, which enforces its own bounds.
	-- This allows the  PerRepoServerState to shut down while 
	-- an Annex action is still running.
	| LockRunner

data ActivityIndicator = ActivityIndicator
	{ activityStart :: STM ()
	, activityEnd :: STM ()
	}

-- | Each call makes a new independent AnnexWorker state.
type AnnexWorkerMaker = IO AnnexWorker

type ProxyRunnerMap = TMVar (AnnexWorkerMaker, M.Map ProxyConnectionKey ProxyRunner)

data ProxyRunner = ProxyRunner (TMVar Annex.AnnexState) Annex.AnnexRead

type ProxyConnectionPool = LRU ProxyConnectionKey ProxyConnection

mkProxyConnectionPool :: IO (TMVar ProxyConnectionPool)
mkProxyConnectionPool = newTMVarIO emptyLRU

type ProxyConnectionPoolSize = Int

-- A key that can be used to look up a ProxyConnection.
data BaseProxyConnectionKey = BaseProxyConnectionKey
	{ proxyConnectionRepoUUID :: UUID
	-- ^ The repository that is serving the proxy connection.
	, proxyConnectionUUID :: UUID
	-- ^ The UUID that is being proxied.
	, proxyConnectionClientUUID :: UUID
	, proxyConnectionBypass :: [UUID]
	, proxyProtocolVersion :: P2P.ProtocolVersion
	}
	deriving (Eq, Ord)

-- The Unique allows storing multiple otherwise identical ones
-- in a LRU. 
--
-- The order is important; this allows using Data.Map.lookupGE
-- with a BaseProxyConnectionKey.
type ProxyConnectionKey = (BaseProxyConnectionKey, Maybe Unique)

mkProxyConnectionKey :: UUID -> ConnectionParams -> Maybe Unique -> ProxyConnectionKey
mkProxyConnectionKey repouuid connparams unique = (k, unique)
  where
	k = BaseProxyConnectionKey
		{ proxyConnectionRepoUUID = repouuid
		, proxyConnectionUUID = connectionServerUUID connparams
		, proxyConnectionClientUUID = connectionClientUUID connparams
		, proxyConnectionBypass = connectionBypass connparams
		, proxyProtocolVersion = connectionProtocolVersion connparams
		}

data ProxyConnection = ProxyConnection
	{ proxyConnectionRemoteUUID :: UUID
	, proxyConnectionSelector :: ProxySelector
	, proxyConnectionCloser :: Annex ()
	, proxyConnectionConcurrency :: Proxy.ConcurrencyConfig
	, proxyConnectionKey :: ProxyConnectionKey
	}

instance Show ProxyConnection where
	show pc = unwords
		[ "ProxyConnection"
		, show (proxyConnectionRemoteUUID pc)
		]
