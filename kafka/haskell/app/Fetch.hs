-- | Fetch (key 1, version 16): hands back what's stored in the partitions a consumer asks for.
module Fetch (respond) where

import qualified Data.ByteString as B
import qualified Data.ByteString.Char8 as BC
import Data.Int (Int16, Int32)
import System.Directory (doesFileExist)
import System.FilePath ((</>))

import ClusterMetadata
import RecordBatches (nextOffset)
import Request
import qualified WireReader as R
import qualified WireWriter as W

noError, unknownTopicId :: Int16
noError = 0
unknownTopicId = 100

respond :: FilePath -> ClusterMetadata -> Request -> IO (Either String W.Builder)
respond logDirectory metadata request =
  case R.evalReader parseTopics (requestBody request) of
    Left err -> pure (Left err)
    Right topics -> do
      topicResponses <- mapM writeTopic topics
      pure . Right $
        W.int32 0 -- throttle_time_ms
          <> W.int16 noError
          <> W.int32 0 -- session_id: we don't do fetch sessions
          <> W.compactArrayLength (length topics)
          <> mconcat topicResponses
          <> W.emptyTaggedFields
  where
    writeTopic (topic, partitions) = do
      partitionResponses <- mapM (writePartition logDirectory (topicWithId metadata topic)) partitions
      pure $
        W.uuid topic
          <> W.compactArrayLength (length partitions)
          <> mconcat partitionResponses
          <> W.emptyTaggedFields

writePartition :: FilePath -> Maybe Topic -> Int32 -> IO W.Builder
writePartition _ Nothing index =
  pure $
    W.int32 index
      <> W.int16 unknownTopicId
      <> W.int64 (-1) -- high watermark
      <> W.int64 (-1) -- last stable offset
      <> W.int64 (-1) -- log start offset
      <> W.compactArrayLength 0 -- no aborted transactions
      <> W.int32 (-1) -- preferred read replica
      <> W.compactBytes (Just B.empty)
      <> W.emptyTaggedFields
writePartition logDirectory (Just topic) index = do
  -- The log on disk already holds whole record batches, in exactly the format
  -- the response wants, so they're sent back byte for byte.
  let path = logDirectory </> (BC.unpack (topicName topic) ++ "-" ++ show index) </> logFileName
  exists <- doesFileExist path
  records <- if exists then B.readFile path else pure B.empty
  let highWatermark = nextOffset records
  pure $
    W.int32 index
      <> W.int16 noError
      <> W.int64 highWatermark
      <> W.int64 highWatermark -- last stable offset: no transactions here, so the same
      <> W.int64 0 -- log start offset
      <> W.compactArrayLength 0 -- no aborted transactions
      <> W.int32 (-1) -- preferred read replica: none, read from us
      <> W.compactBytes (Just records)
      <> W.emptyTaggedFields

-- | The topics asked about, as (topic ID, partition indexes).
parseTopics :: R.Reader [(B.ByteString, [Int32])]
parseTopics = do
  _maxWaitMs <- R.int32
  _minBytes <- R.int32
  _maxBytes <- R.int32
  _isolationLevel <- R.int8
  _sessionId <- R.int32
  _sessionEpoch <- R.int32
  -- Forgotten topics and the rack ID follow. They don't affect what we send back.
  R.compactArray $ do
    topic <- R.uuid
    partitions <- R.compactArray $ do
      index <- R.int32
      _currentLeaderEpoch <- R.int32
      _fetchOffset <- R.int64
      _lastFetchedEpoch <- R.int32
      _logStartOffset <- R.int64
      _partitionMaxBytes <- R.int32
      R.skipTaggedFields
      pure index
    R.skipTaggedFields
    pure (topic, partitions)
