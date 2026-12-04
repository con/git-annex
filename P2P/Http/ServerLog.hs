{- HTTP server logging
 -
 - Copyright 2026 Joey Hess <id@joeyh.name>
 -
 - Licensed under the GNU AGPL version 3 or higher.
 -}

{-# LANGUAGE OverloadedStrings #-}

module P2P.Http.ServerLog where

import Common
import Utility.Debug
import Utility.SafeOutput
import qualified Utility.FileIO as F

import Network.Wai
import Network.HTTP.Types
import Data.Time.Clock
import Data.Time.Format
import Data.Char

mkServerLogger
	:: Maybe OsPath
	-> IO (Request -> Status -> Maybe Integer -> IO ())
mkServerLogger mlogfile = do
	(gettime, filelogger) <- case mlogfile of
		Just logfile -> do
			h <- F.openFile logfile AppendMode
			let logger = \logline -> do
				hPutStrLn h $ safeOutput logline
				hFlush h
			return (Just <$> getCurrentTime, logger)
		Nothing -> return (pure Nothing, const noop)
	debugselector <- getDebugSelector
	return $ \request status sz -> do
		t <- gettime
		let logline = commonLogFormat request status sz t
		filelogger logline
		Utility.Debug.fastDebug debugselector "P2P.ServerLog" logline

-- NCSA common log format plus user-agent at the end.
commonLogFormat :: Request -> Status -> Maybe Integer -> Maybe UTCTime -> String
commonLogFormat request status sz date = unwords
	[ drophostport (show (remoteHost request))
	, "-"
	, "-"
	, maybe "-" (formatTime defaultTimeLocale dateformat) date
	, "\"" ++ decodeBS (requestMethod request)
	, decodeBS (rawPathInfo request) ++ decodeBS (rawQueryString request)
	, show (httpVersion request) ++ "\""
	, show (statusCode status)
	, maybe "-" show sz
	, case requestHeaderUserAgent request of
		Nothing -> ""
		Just ua -> "\"" ++ decodeBS ua ++ "\""
	]
  where
	drophostport = dropWhileEnd (\c -> c == ':' || isNumber c)
	dateformat = "[%d/%b/%Y:%H:%M:%S %z]"

