{- P2P protocol over HTTP, served repos
 -
 - Copyright 2024-2026 Joey Hess <id@joeyh.name>
 -
 - Licensed under the GNU AGPL version 3 or higher.
 -}

module P2P.Http.ServedRepo where

import Command hiding (jobsOption, cpusOption)
import P2P.Http.Types.ServedRepo
import Database.RepoIndex
import qualified Annex
import qualified Git
import qualified Git.Construct
import Logs.Proxy
import Annex.UUID
import Annex.Action
import Annex.BranchState

import qualified Data.Map as M
import qualified Data.Set as S

-- Serve a single repo.
singleServedRepo :: Git.Repo -> IO ServedRepo
singleServedRepo repo = getServedRepo (Git.repoPath repo) repo

-- Use only repos that are listed in the index.
-- They are not listed here, instead will be loaded on demand.
indexedServedRepos :: IO [ServedRepo]
indexedServedRepos = return []

-- Adds a single repo to the index.
addRepoIndex :: Git.Repo -> RepoIndexHandle -> IO ()
addRepoIndex r indexhandle = 
	getServedRepo (Git.repoPath r) r >>=
			mkServedRepoCache r >>= \case
				Just sr -> recordServedRepo indexhandle sr
				Nothing -> giveup $ "Unable to stat git config file"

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
walkReposInDirs dirs repoaction = gotop S.empty [] dirs
  where
	gotop _ c [] = do
		return c
	gotop s c (d:ds) = do
		(s', c') <- go s c =<< dirContents d
		gotop s' c' ds

	go s c [] = return (s, c)
	go s c (f:fs) = Git.Construct.checkForRepo f >>= \case
		Just loc -> do
			r <- repoaction f (Git.Construct.newFrom loc)
			go s (r:c) fs
		Nothing -> do
			f' <- canonicalizePath f
			-- Avoid following symlink loops, eg foo -> .
			if S.member f' s
				then go s c fs
				else do
					let s' = S.insert f' s
					-- Ignore any errors getting the
					-- contents of a subdirectory.
					(s'', c') <- catchNonAsync
						(go s' c =<< dirContents f)
						(const (return (s', c)))
					go s'' c' fs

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

getServedRepo :: OsPath -> Git.Repo -> IO ServedRepo
getServedRepo repopath r = fst <$> getServedRepo' repopath r

-- The returned Git.Repo has been passed through Annex.new.
getServedRepo' :: OsPath -> Git.Repo -> IO (ServedRepo, Git.Repo)
getServedRepo' repopath r = do
	strd <- Annex.new r
	Annex.eval strd $ do
		-- This speeds up reading the git-annex branch,
		-- by avoiding Annex.Branch.update doing anything.
		enableInteractiveBranchAccess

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
