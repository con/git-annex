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
	servedRepo,
	isServedRepoCacheValid,
	withDb,
	openDb,
	closeDb,
	flushDb,
	recordServedRepo,
	removeServedRepo,
	lookupServedRepoUUID,
	lookupServedRepoUUID',
	lookupServedRepoPath,
	listServedRepos,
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
  RepoUUIDIndex uuid path
Proxies
  uuid UUID
  servedBy UUID
  ProxyIndex uuid
|]

-- A cached ServedRepo. A change to the git config file invalidates the
-- cache, so the path to the file, and its InodeCache are also recorded.
data ServedRepoCache = ServedRepoCache
	{ servedRepo_ :: ServedRepo
	, configFile_ :: OsPath
	, configFileInodeCache_ :: InodeCache
	}

servedRepo :: ServedRepoCache -> ServedRepo
servedRepo = servedRepo_

-- Smart constructor. Ensures that the path to the repository is always
-- absolute. And generates the inode cache of the git config file.
mkServedRepoCache :: Git.Repo -> ServedRepo -> IO (Maybe ServedRepoCache)
mkServedRepoCache r sr = do
	absrepopath <- absPath (repoPath sr)
	-- The path to the git config file is relative to
	-- the served repo path, since that is usually the shortest
	-- form.
	relgitconfig <- relPathDirToFile absrepopath gitconfig
	genInodeCache gitconfig noTSDelta >>= \case
		Nothing -> return Nothing
		Just ic -> return $ Just $ ServedRepoCache
			{ servedRepo_ = sr { repoPath = absrepopath }
			, configFile_ = relgitconfig
			, configFileInodeCache_ = ic
			}
  where
	gitconfig = Git.Config.file r

-- Checks if the git config file is still in the same location
-- and has not changed since the information was cached in the index.
isServedRepoCacheValid :: ServedRepoCache -> IO Bool
isServedRepoCacheValid sr = do
	let gitconfig = repoPath (servedRepo_ sr) </> configFile_ sr
	genInodeCache gitconfig noTSDelta >>= \case
		Nothing -> return False
		Just ic -> return (compareStrong ic (configFileInodeCache_ sr))

toServedRepoCache :: Repos -> ServedRepoCache
toServedRepoCache v = ServedRepoCache
	{ servedRepo_ = ServedRepo
		{ repoPath = convpath (reposPath v)
		, repoUUID = reposUuid v
		, repoProxies = case reposProxies v of
			[] -> Nothing
			l -> Just $ S.fromList $ map fromProxyField l
		}
	, configFile_ = convpath (reposConfigFile v)
	, configFileInodeCache_ = reposConfigFileInodeCache v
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

withDb :: Bool -> OsPath -> (RepoIndexHandle -> IO a) -> IO a
withDb createdb p = bracket (openDb createdb p) closeDb

openDb :: Bool -> OsPath -> IO RepoIndexHandle
openDb createdb parentdir = do
	let dbdir = parentdir </> literalOsPath "annexrepoindex"
	let db = dbdir </> literalOsPath "db"
	unlessM (doesFileExist db) $ do
		unless createdb $
			giveup $ "There is no " <> fromOsPath dbdir
				<> " in " <> fromOsPath parentdir
		initDb' (createDirectoryIfMissing True) (const noop) (const noop) db $
			void $ runMigrationSilent migrateRepoIndex
	h <- H.openDbQueue db "repos"
	return $ RepoIndexHandle h

closeDb :: RepoIndexHandle -> IO ()
closeDb (RepoIndexHandle h) = H.closeDbQueue h

flushDb :: RepoIndexHandle -> IO ()
flushDb (RepoIndexHandle h) = H.flushDbQueue h

{- Adds or updates a ServedRepo. -}
recordServedRepo :: RepoIndexHandle -> ServedRepoCache -> IO ()
recordServedRepo (RepoIndexHandle h) servedrepocache = 
	H.queueDb h checkcommit $ do
		let r = Repos repopath
			(repoUUID servedrepo)
			proxyfields
			configfile
			(configFileInodeCache_ servedrepocache)
		void $ upsertBy
			(RepoPathIndex repopath)
			r
			[ ReposUuid =. repoUUID servedrepo
			, ReposProxies =. proxyfields
			, ReposConfigFile =. configfile
			, ReposConfigFileInodeCache =. configFileInodeCache_ servedrepocache
			]
		deleteWhere [ ProxiesServedBy ==. repoUUID servedrepo ]
		forM_ proxies $ \proxy ->
			insertUnique_ $ Proxies
				(proxyRemoteUUID proxy)
				(repoUUID servedrepo)
  where
	proxies = maybe [] S.toList (repoProxies servedrepo)
	proxyfields = map ProxyField proxies
	servedrepo = servedRepo_ servedrepocache
	repopath = SByteString $ fromOsPath $ repoPath servedrepo
	configfile = SByteString $ fromOsPath $ configFile_ servedrepocache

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
lookupServedRepoPath (RepoIndexHandle h) p = do
	p' <- absPath p
	H.queryDbQueue h $
		fmap (toServedRepoCache . entityVal)
			<$> getBy (RepoPathIndex $ SByteString (fromOsPath p'))

listServedRepos :: RepoIndexHandle -> IO [ServedRepoCache]
listServedRepos (RepoIndexHandle h) = H.queryDbQueue h $
	fmap (toServedRepoCache . entityVal)
		<$> selectList [] []

-- Commit queue after 1000 changes
checkcommit :: H.QueueSize -> H.LastCommitTime -> IO Bool
checkcommit sz _ = return (sz > 1000)
