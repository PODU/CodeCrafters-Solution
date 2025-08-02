-- | Downloads pieces from several peers at once. Pieces sit in a shared queue
-- (a TVar) and each peer gets its own thread that takes the next one. If a
-- peer fails, its piece goes back in the queue for another peer, and that
-- peer is dropped.
module Downloader
  ( Downloader (..)
  , downloadPiece
  , downloadAll
  ) where

import Control.Concurrent (forkFinally)
import Control.Concurrent.MVar
import Control.Concurrent.STM
import Control.Exception (bracket, onException)
import Control.Monad (when)
import qualified Data.ByteString as B
import Data.Maybe (fromMaybe)
import Failure
import PeerConnection (Connection, Peer)
import qualified PeerConnection
import System.IO
import Torrent
import qualified Tracker

maxPeers :: Int
maxPeers = 5

data Downloader = Downloader
  { torrent :: Torrent
  , peers :: [Peer]
  , withExtensions :: Bool
  }

-- | The pieces nobody has taken yet, and how many are still missing.
type Queue = TVar ([Int], Int)

data Next = Done | Take Int

downloadPiece :: Downloader -> Int -> FilePath -> IO ()
downloadPiece downloader index output = download downloader [index] output (Just 0)

downloadAll :: Downloader -> FilePath -> IO ()
downloadAll downloader output = download downloader [0 .. pieceCount (torrent downloader) - 1] output Nothing

-- | Writes each piece to the file as soon as it arrives. An offset of 0 puts
-- everything at the start, for single-piece downloads. Nothing puts each
-- piece at its real place in the file.
download :: Downloader -> [Int] -> FilePath -> Maybe Integer -> IO ()
download downloader pieces output offset
  | null (peers downloader) = failure "the tracker didn't give us any peers"
  | otherwise = do
      queue <- newTVarIO (pieces, length pieces)
      withBinaryFile output WriteMode $ \file -> do
        -- One lock for the file, so a seek and its write go together.
        fileLock <- newMVar file
        finished <- mapM (start (work downloader queue fileLock offset)) (take maxPeers (peers downloader))
        mapM_ takeMVar finished
      (_, remaining) <- readTVarIO queue
      when (remaining > 0) $
        failure ("every peer failed with " ++ show remaining ++ " piece(s) still missing")
  where
    start worker peer = do
      done <- newEmptyMVar
      _ <- forkFinally (worker peer) (\_ -> putMVar done ())
      pure done

work :: Downloader -> Queue -> MVar Handle -> Maybe Integer -> Peer -> IO ()
work downloader queue fileLock offset peer = do
  let t = torrent downloader
  result <-
    attempt $
      bracket
        (PeerConnection.open peer (infoHash t) (withExtensions downloader))
        PeerConnection.close
        (\connection -> workLoop connection t queue fileLock offset)
  case result of
    Left message -> hPutStrLn stderr ("Giving up on peer " ++ Tracker.describe peer ++ ": " ++ message)
    Right () -> pure ()

workLoop :: Connection -> Torrent -> Queue -> MVar Handle -> Maybe Integer -> IO ()
workLoop connection t queue fileLock offset = do
  next <- atomically takePiece
  case next of
    Done -> pure ()
    Take index -> do
      ( do
          expectedHash <- case drop index (pieceHashes t) of
            hash : _ | index >= 0 -> pure hash
            _ -> failure ("there's no piece " ++ show index)
          contents <- PeerConnection.downloadPiece connection index (sizeOfPiece t index) expectedHash
          withMVar fileLock $ \file -> do
            hSeek file AbsoluteSeek (fromMaybe (toInteger index * toInteger (pieceLength t)) offset)
            B.hPut file contents
          atomically (modifyTVar' queue (\(rest, remaining) -> (rest, remaining - 1)))
        )
        -- Someone else can have a go.
        `onException` atomically (modifyTVar' queue (\(rest, remaining) -> (index : rest, remaining)))
      workLoop connection t queue fileLock offset
  where
    -- With nothing to take, other workers still have pieces in hand that may
    -- come back, so wait until something changes.
    takePiece = do
      state <- readTVar queue
      case state of
        (_, 0) -> pure Done
        (index : rest, remaining) -> writeTVar queue (rest, remaining) >> pure (Take index)
        ([], _) -> retry
