module Main (main) where

import Control.Exception (IOException, catch)
import Data.Maybe (fromMaybe)
import Routes (newRoutes)
import Server (serve)
import System.Environment (getArgs, lookupEnv)
import System.Exit (exitFailure)
import System.IO (hPutStrLn, stderr)
import Text.Read (readMaybe)

defaultPort :: Int
defaultPort = 4221

-- | ./your_program.sh [--directory <dir>]
main :: IO ()
main = do
  args <- getArgs
  directory <- maybe usage pure (parseArgs args)
  -- PORT lets several servers run side by side when testing locally. The tester never sets it.
  port <- fromMaybe defaultPort . (>>= readMaybe) <$> lookupEnv "PORT"
  routes <- newRoutes directory
  serve routes port `catch` stopped
  where
    usage = hPutStrLn stderr "usage: ./your_program.sh [--directory <dir>]" >> exitFailure

    stopped :: IOException -> IO ()
    stopped err = hPutStrLn stderr ("Server stopped: " ++ show err) >> exitFailure

-- | The --directory, if one was given. Nothing if the arguments make no sense.
parseArgs :: [String] -> Maybe (Maybe FilePath)
parseArgs = go Nothing
  where
    go directory [] = Just directory
    go _ ("--directory" : directory : rest) = go (Just directory) rest
    go _ _ = Nothing
