{- P2P protocol over HTTP, served repos
 -
 - Copyright 2024-2026 Joey Hess <id@joeyh.name>
 -
 - Licensed under the GNU AGPL version 3 or higher.
 -}

module P2P.Http.ServedRepo where

import Command hiding (jobsOption, cpusOption)
import P2P.Http.Server
import P2P.Http.Types.ServedRepo
import Database.RepoIndex
import qualified Git
import qualified Git.Construct
import qualified Utility.RawFilePath as R

import System.PosixCompat.Files (isSymbolicLink)
import qualified Data.Map as M
import qualified Data.Set as S

-- Serve a single repo.
singleServedRepo :: Git.Repo -> IO ServedRepo
singleServedRepo repo = getServedRepo (Git.repoPath repo) repo

-- Use only repos that are listed in the index.
-- They are not listed here, instead will be loaded on demand.
indexedServedRepos :: IO [ServedRepo]
indexedServedRepos = return []

-- Scan a directory for new/changed repositories and update
-- the index. Does not remove deleted repositories from the index.
addDirectoryIndex :: RepoIndexHandle -> OsPath -> IO ()
addDirectoryIndex indexhandle dir = void $
	updateDirectoryIndex indexhandle [dir] mempty

-- Scan the directories for new/changed repositories,
-- update the index, and return an UpdateResult.
updateDirectoryIndex :: RepoIndexHandle -> [OsPath] -> UpdateRepos
updateDirectoryIndex _ [] _ = return $ UpdateResult []
updateDirectoryIndex indexhandle dirs _ = do
	res <- walkReposInDirs dirs $ \p r ->
		lookupServedRepoPath indexhandle p >>= \case
			Nothing -> add p r
			Just repocache -> 
				ifM (isServedRepoCacheValid repocache)
					( return Nothing
					, add p r
					)
	let r = catMaybes res
	unless (null r) $
		flushDb indexhandle
	return $ UpdateResult r
  where
	add p r = tryNonAsync (getServedRepo' p r) >>= \case
		Right (servedrepo, r') ->
			mkServedRepoCache r' servedrepo >>= \case
				Just repocache  -> do
					recordServedRepo indexhandle repocache
					return $ Just $ AddedRepo
						(repoUUID servedrepo)
						servedrepo
				Nothing -> return Nothing
		Left _ -> return Nothing

-- Scan the directories for ServedRepos.
findServedRepos :: [OsPath] -> IO [ServedRepo]
findServedRepos dirs = walkReposInDirs dirs getServedRepo

walkReposInDirs :: [OsPath] -> (OsPath -> Git.Repo -> IO a) -> IO [a]
walkReposInDirs dirs repoaction = concat <$> mapM (walkReposInDir repoaction) dirs

walkReposInDir :: (OsPath -> Git.Repo -> IO a) -> OsPath -> IO [a]
walkReposInDir repoaction d = concat <$> (mapM go =<< dirContents d)
  where
	go f = Git.Construct.checkForRepo f >>= \case
		Just loc -> do
			r <- repoaction f (Git.Construct.newFrom loc)
			return [r]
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

updateReposDirs :: [OsPath] -> UpdateRepos
updateReposDirs dirs m = go M.empty <$> findServedRepos dirs
  where
	go m' [] =
		let s = S.fromList $ M.toList m
		    s' = S.fromList $ M.toList m'
		    added = map (uncurry AddedRepo)
			(S.toList $ S.difference s' s)
		    removed = map (\(u, sr) -> RemovedRepo u (repoPath sr))
			(S.toList $ S.difference s s')
		in UpdateResult $ removed ++ added
	go m' (servedrepo:rest) =
		let m'' = foldl (\n u -> M.insert u servedrepo n) m'
			(servedRepoUUIDs servedrepo)
		in go m'' rest
