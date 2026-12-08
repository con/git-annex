{- P2P protocol over HTTP, served repos types
 -
 - Copyright 2024-2026 Joey Hess <id@joeyh.name>
 -
 - Licensed under the GNU AGPL version 3 or higher.
 -}

module P2P.Http.Types.ServedRepo where

import Annex.Common
import Logs.Proxy (Proxy, proxyRemoteUUID)

import qualified Data.Set as S
import qualified Data.Map as M

data ServedRepo = ServedRepo
	{ repoPath :: OsPath
	, repoUUID :: UUID
	, repoProxies :: Maybe (S.Set Proxy)
	}
	deriving (Eq, Ord)

servedRepoUUIDs :: ServedRepo -> [UUID]
servedRepoUUIDs r = repoUUID r 
	: map proxyRemoteUUID (maybe [] S.toList (repoProxies r))

servedRepoAssoc :: ServedRepo -> [(UUID, ServedRepo)]
servedRepoAssoc r = zip (servedRepoUUIDs r) (repeat r)

-- Finds new and changed repositories for the server to serve.
-- The input is the current map of repositories that is being served.
type UpdateRepos = M.Map UUID ServedRepo -> IO UpdateResult

newtype UpdateResult = UpdateResult [RepoChange]

data RepoChange
	= AddedRepo UUID ServedRepo
	-- ^ This can be the addition of a new repo, a repo being replaced
	-- with a new one with a different UUID, or the addition of a
	-- new proxy to an existing repo.
	| RemovedRepo UUID OsPath
	-- ^ This can be the removal of a repo, or the removal of a proxy
	-- from a repo. The OsPath is the repoPath.
