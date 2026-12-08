{- P2P protocol over HTTP, served repos
 -
 - Copyright 2024-2026 Joey Hess <id@joeyh.name>
 -
 - Licensed under the GNU AGPL version 3 or higher.
 -}

module P2P.Http.Types.ServedRepo where

import Annex.Common
import Logs.Proxy (Proxy, proxyRemoteUUID)

import qualified Data.Set as S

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
