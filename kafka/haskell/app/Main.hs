module Main (main) where

import qualified Data.ByteString.Char8 as BC
import Data.Char (isSpace)
import Data.List (dropWhileEnd)
import System.Directory (doesFileExist)
import System.Environment (getArgs)
import System.IO (BufferMode (NoBuffering), hSetBuffering, stderr, stdout)

import qualified Broker

port :: Int
port = 9092

defaultLogDirectory :: FilePath
defaultLogDirectory = "/tmp/kraft-combined-logs"

main :: IO ()
main = do
  hSetBuffering stdout NoBuffering
  hSetBuffering stderr NoBuffering

  args <- getArgs
  logDirectory <- case args of
    propertiesFile : _ -> logDirectoryFrom propertiesFile
    [] -> pure defaultLogDirectory
  Broker.run port logDirectory

-- | Takes log.dirs from server.properties, the same place a real broker looks.
logDirectoryFrom :: FilePath -> IO FilePath
logDirectoryFrom propertiesFile = do
  exists <- doesFileExist propertiesFile
  contents <- if exists then BC.unpack <$> BC.readFile propertiesFile else pure ""
  let entries =
        [ (trim key, trim (drop 1 value))
        | line <- map trim (lines contents)
        , isProperty line
        , let (key, value) = break (`elem` "=:") line
        , not (null value)
        ]
      -- A later entry wins, as with java.util.Properties.
      directories = maybe defaultLogDirectory id (lookup "log.dirs" (reverse entries))
  -- log.dirs can list several directories. We only ever use the first.
  pure (trim (takeWhile (/= ',') directories))
  where
    trim = dropWhileEnd isSpace . dropWhile isSpace
    isProperty (c : _) = c `notElem` "#!"
    isProperty [] = False
