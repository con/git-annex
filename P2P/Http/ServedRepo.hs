{- P2P protocol over HTTP, served repos
 -
 - Copyright 2024-2026 Joey Hess <id@joeyh.name>
 -
 - Licensed under the GNU AGPL version 3 or higher.
 -}

module P2P.Http.ServedRepo where

import Command hiding (jobsOption, cpusOption)
import P2P.Http.Server
import P2P.Http.Types.State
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

-- Scan the directories for new/changed/deleted repositories,
-- update the index, and return an UpdateResult.
updateDirectoryIndex
	:: RepoIndexHandle
	-> [OsPath]
	-> M.Map UUID ServedRepo
	-- ^ This is not used, because when indexedServedRepos was used,
	-- the servedRepos map does not contain every ServedRepo that
	-- is in the index.
	-> IO UpdateResult
updateDirectoryIndex _ [] _ = return $ UpdateResult []
updateDirectoryIndex indexhandle dirs _ = do
	undefined -- XXX

-- Scan a directory for new/changed/deleted repositories and update
-- the index.
addDirectoryIndex :: RepoIndexHandle -> OsPath -> IO ()
addDirectoryIndex indexhandle dir = void $
	updateDirectoryIndex indexhandle [dir] mempty

-- Scan the directories for ServedRepos.
findServedRepos :: [OsPath] -> IO [ServedRepo]
findServedRepos dirs = do
	files <- concat
		<$> mapM dirContents dirs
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

updateReposDirs :: [OsPath] -> UpdateRepos
updateReposDirs dirs m = go M.empty <$> findServedRepos dirs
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
