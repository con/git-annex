{- Sqlite database used to index git-annex repos for p2phttp.
 -
 - Copyright 2026 Joey Hess <id@joeyh.name>
 -:
 - Licensed under the GNU AGPL version 3 or higher.
 -}

{-# LANGUAGE QuasiQuotes, TypeFamilies, TemplateHaskell #-}
{-# LANGUAGE OverloadedStrings, GADTs, FlexibleContexts #-}
{-# LANGUAGE MultiParamTypeClasses, GeneralizedNewtypeDeriving #-}
{-# LANGUAGE DataKinds, FlexibleInstances #-}
{-# LANGUAGE RankNTypes #-}
{-# LANGUAGE UndecidableInstances #-}
{-# LANGUAGE TypeOperators #-}
{-# LANGUAGE DerivingStrategies #-}
{-# LANGUAGE StandaloneDeriving #-}

module Database.RepoIndex (
	RepoIndexHandle,
	ServedRepoCache,
	mkServedRepoCache,
	withDb,
	openDb,
	closeDb,
	recordServedRepo,
	removeServedRepo,
	lookupServedRepoUUID,
	lookupServedRepoUUID',
	lookupServedRepoPath,
) where

import qualified Database.Queue as H
import Database.Init
import Database.Types
import Utility.InodeCache
import P2P.Http.Types.ServedRepo
import Logs.Proxy (Proxy(..))
import Annex.Common
import qualified Git
import qualified Git.Config

import Database.Persist.Sql hiding (Key)
import Database.Persist.TH
import qualified Data.Set as S
import qualified Data.Text as T

data RepoIndexHandle = RepoIndexHandle H.DbQueue

share [mkPersist sqlSettings, mkMigrate "migrateRepoIndex"] [persistLowerCase|
Repos
  path SByteString
  uuid UUID
  proxies [ProxyField]
  configFile SByteString
  configFileInodeCache InodeCache
  RepoPathIndex path
  RepoUUIDIndex uuid
Proxies
  uuid UUID
  servedBy UUID
  ProxyIndex uuid
|]

-- A cached ServedRepo. A change to the git config file invalidates the
-- cache, so the path to the file, and its InodeCache are also recorded.
data ServedRepoCache = ServedRepoCache
	{ servedRepo :: ServedRepo
	, configFile :: OsPath
	, configFileInodeCache :: InodeCache
	}

mkServedRepoCache :: Git.Repo -> ServedRepo -> IO (Maybe ServedRepoCache)
mkServedRepoCache r sr = do
	-- Store absolute paths to the served repo.
	absrepopath <- absPath (repoPath sr)
	-- The path to the git config file is relative to
	-- the served repo path, since that is usually the shortest
	-- form.
	relgitconfig <- relPathDirToFile absrepopath gitconfig
	genInodeCache gitconfig noTSDelta >>= \case
		Nothing -> return Nothing
		Just ic -> return $ Just $ ServedRepoCache
			{ servedRepo = sr { repoPath = absrepopath }
			, configFile = relgitconfig
			, configFileInodeCache = ic
			}
  where
	gitconfig = Git.Config.file r

toServedRepoCache :: Repos -> ServedRepoCache
toServedRepoCache v = ServedRepoCache
	{ servedRepo = ServedRepo
		{ repoPath = convpath (reposPath v)
		, repoUUID = reposUuid v
		, repoProxies = case reposProxies v of
			[] -> Nothing
			l -> Just $ S.fromList $ map fromProxyField l
		}
	, configFile = convpath (reposConfigFile v)
	, configFileInodeCache =  reposConfigFileInodeCache v
	}
  where
	convpath (SByteString p) = toOsPath p

newtype ProxyField = ProxyField { fromProxyField :: Proxy }

instance PersistField ProxyField where
	toPersistValue (ProxyField p) = toPersistValue
		( proxyRemoteUUID p
		, SByteString (encodeBS (proxyRemoteName p))
		)
	fromPersistValue v = mkproxy <$> go
	  where
	 	go :: Either T.Text (UUID, SByteString)
		go = fromPersistValue v
		mkproxy (u, SByteString n) = ProxyField (Proxy u (decodeBS n))

withDb :: OsPath -> (RepoIndexHandle -> IO a) -> IO a
withDb p = bracket (openDb p) closeDb

{- Opens the database, creating it if it doesn't exist yet. -}
openDb :: OsPath -> IO RepoIndexHandle
openDb parentdir = do
	let dbdir = parentdir </> literalOsPath "annexrepoindex"
	let db = dbdir </> literalOsPath "db"
	unlessM (doesFileExist db) $
		initDb' (createDirectoryIfMissing True) (const noop) (const noop) db $
			void $ runMigrationSilent migrateRepoIndex
	h <- H.openDbQueue db "repos"
	return $ RepoIndexHandle h

closeDb :: RepoIndexHandle -> IO ()
closeDb (RepoIndexHandle h) = H.closeDbQueue h

{- Adds or updates a ServedRepo. -}
recordServedRepo :: RepoIndexHandle -> ServedRepoCache -> IO ()
recordServedRepo (RepoIndexHandle h) servedrepocache = 
	H.queueDb h checkcommit $ do
		let r = Repos repopath
			(repoUUID servedrepo)
			proxyfields
			configfile
			(configFileInodeCache servedrepocache)
		void $ upsertBy
			(RepoPathIndex repopath)
			r
			[ ReposUuid =. repoUUID servedrepo
			, ReposProxies =. proxyfields
			, ReposConfigFile =. configfile
			, ReposConfigFileInodeCache =. configFileInodeCache servedrepocache
			]
		deleteWhere [ ProxiesServedBy ==. repoUUID servedrepo ]
		forM_ proxies $ \proxy ->
			insertUnique_ $ Proxies
				(proxyRemoteUUID proxy)
				(repoUUID servedrepo)
  where
	proxies = maybe [] S.toList (repoProxies servedrepo)
	proxyfields = map ProxyField proxies
	servedrepo = servedRepo servedrepocache
	repopath = SByteString $ fromOsPath $ repoPath servedrepo
	configfile = SByteString $ fromOsPath $ configFile servedrepocache

removeServedRepo :: RepoIndexHandle -> ServedRepoCache -> IO ()
removeServedRepo (RepoIndexHandle h) servedrepocache =
	H.queueDb h checkcommit $ do
		deleteWhere
			[ ProxiesServedBy ==. repoUUID servedrepo ]
		deleteWhere
			[ ReposUuid ==. repoUUID servedrepo
			, ReposPath ==. SByteString (fromOsPath $ repoPath servedrepo)
			]
  where
	servedrepo = servedRepo servedrepocache

{- The UUID can be the UUID of the git-annex repository, or for one of the
 - remotes it proxies for. -}
lookupServedRepoUUID :: RepoIndexHandle -> UUID -> IO (Maybe ServedRepo)
lookupServedRepoUUID h u = fmap servedRepo <$> lookupServedRepoUUID' h u

lookupServedRepoUUID' :: RepoIndexHandle -> UUID -> IO (Maybe ServedRepoCache)
lookupServedRepoUUID' (RepoIndexHandle h) u = H.queryDbQueue h $
	getservedrepo u >>= \case
		Just r -> return (Just r)
		Nothing ->
			selectFirst [ProxiesUuid ==. u] [] >>= \case
				Just u' -> getservedrepo $
					proxiesServedBy $ entityVal u'
				Nothing -> return Nothing
  where
	getservedrepo u' = fmap (toServedRepoCache . entityVal)
		<$> selectFirst [ReposUuid ==. u'] []

lookupServedRepoPath :: RepoIndexHandle -> OsPath -> IO (Maybe ServedRepoCache)
lookupServedRepoPath (RepoIndexHandle h) p = H.queryDbQueue h $
	fmap (toServedRepoCache . entityVal)
		<$> selectFirst [ReposPath ==. SByteString (fromOsPath p)] []

-- Commit queue after 1000 changes
checkcommit :: H.QueueSize -> H.LastCommitTime -> IO Bool
checkcommit sz _ = return (sz > 1000)
