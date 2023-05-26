{-# LANGUAGE ScopedTypeVariables #-}

-- | The append-only file: every write, in the same format clients send it, so
-- it can be replayed after a restart. A manifest next to it names the file
-- currently being written to.
module Redis.Aof
  ( openAof
  , appendAof
  ) where

import Control.Exception (IOException, try)
import Control.Monad (forM_, unless)
import Data.ByteString (ByteString)
import qualified Data.ByteString as BS
import qualified Data.ByteString.Char8 as BC
import Data.Char (toLower)
import qualified Data.Map.Strict as M
import Redis.Config (Config, configGet)
import Redis.Resp (ProtocolError, bulkArray, readCommand, readerFromBytes)
import Redis.Sys (createDirectories, fsyncHandle, joinPath)
import Redis.Types (Aof (..))
import System.IO (IOMode (AppendMode), hFlush, openBinaryFile)

-- | Sets up the directory, manifest and file if they're missing, replays
-- whatever is already there, and opens the file for appending.
openAof :: Config -> ([ByteString] -> IO ()) -> IO Aof
openAof cfg replay = do
  let get name = maybe "" id (configGet cfg name)
      directory = get "dir" `joinPath` get "appenddirname"
      baseName = get "appendfilename"
      manifest = directory `joinPath` (baseName ++ ".manifest")
  existing <- readMaybe manifest
  fileName <- case existing of
    Just content -> pure (incrementalFileIn content baseName)
    Nothing -> do
      createDirectories directory
      let name = baseName ++ ".1.incr.aof"
      BS.writeFile (directory `joinPath` name) BS.empty
      BS.writeFile manifest (BC.pack ("file " ++ name ++ " seq 1 type i\n"))
      pure name
  let file = directory `joinPath` fileName
  contents <- readMaybe file
  forM_ contents (replayFrom replay)
  h <- openBinaryFile file AppendMode
  pure (Aof h (map toLower (get "appendfsync") == "always"))

-- | Writes one command; with appendfsync always it's on disk before we return.
appendAof :: Aof -> [ByteString] -> IO ()
appendAof aof command = do
  BS.hPut (aofHandle aof) (bulkArray command)
  if aofAlways aof then fsyncHandle (aofHandle aof) else hFlush (aofHandle aof)

readMaybe :: FilePath -> IO (Maybe ByteString)
readMaybe path = do
  r <- try (BS.readFile path)
  pure $ case r of
    Left (_ :: IOException) -> Nothing
    Right b -> Just b

-- | Manifest lines look like: file appendonly.aof.1.incr.aof seq 1 type i
-- If there are several incremental files, the last one is the newest.
incrementalFileIn :: ByteString -> String -> String
incrementalFileIn content baseName =
  case [name | line <- BC.lines content, Just name <- [incrementalName (BC.words line)]] of
    [] -> baseName ++ ".1.incr.aof"
    names -> BC.unpack (last names)
  where
    incrementalName ws =
      let fields = M.fromList (pairs ws)
       in case (M.lookup (BC.pack "file") fields, M.lookup (BC.pack "type") fields) of
            (Just name, Just t) | t == BC.pack "i" -> Just name
            _ -> Nothing
    pairs (a : b : rest) = (a, b) : pairs rest
    pairs _ = []

-- | A crash can leave half a command at the end. Everything before it still counts.
replayFrom :: ([ByteString] -> IO ()) -> ByteString -> IO ()
replayFrom replay contents = do
  reader <- readerFromBytes contents
  let loop = do
        next <- try (readCommand reader)
        case next of
          Left (_ :: ProtocolError) -> pure ()
          Right Nothing -> pure ()
          Right (Just command) -> do
            unless (null command) (replay command)
            loop
  loop
