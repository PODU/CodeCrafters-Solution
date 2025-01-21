-- | Produce (key 0, version 11): appends the record batches a producer sends to the partitions' logs.
module Produce (respond) where

import Control.Concurrent.MVar (MVar, withMVar)
import Control.Exception (evaluate)
import Data.ByteString (ByteString)
import qualified Data.ByteString as B
import qualified Data.ByteString.Char8 as BC
import Data.Int (Int16, Int32, Int64)
import Data.Maybe (fromMaybe, isJust)
import System.Directory (createDirectoryIfMissing, doesFileExist)
import System.FilePath ((</>))

import ClusterMetadata
import RecordBatches (nextOffset, withBaseOffset)
import Request
import qualified WireReader as R
import qualified WireWriter as W

noError, unknownTopicOrPartition :: Int16
noError = 0
unknownTopicOrPartition = 3

-- | The lock serializes appends, so concurrent producers never get the same offsets.
respond :: MVar () -> FilePath -> ClusterMetadata -> Request -> IO (Either String W.Builder)
respond appendLock logDirectory metadata request =
  case R.evalReader parseTopics (requestBody request) of
    Left err -> pure (Left err)
    Right topics -> do
      topicResponses <- mapM writeTopic topics
      pure . Right $
        W.compactArrayLength (length topics)
          <> mconcat topicResponses
          <> W.int32 0 -- throttle_time_ms
          <> W.emptyTaggedFields
  where
    writeTopic (name, partitions) = do
      let known = topicNamed metadata name
      partitionResponses <- mapM (writePartition known name) partitions
      pure $
        W.compactString (Just name)
          <> W.compactArrayLength (length partitions)
          <> mconcat partitionResponses
          <> W.emptyTaggedFields

    writePartition known name (index, records) = do
      result <-
        if isJust (known >>= (`topicPartition` index))
          then do
            baseOffset <- append appendLock logDirectory name index records
            pure $
              W.int32 index
                <> W.int16 noError
                <> W.int64 baseOffset
                <> W.int64 (-1) -- log_append_time_ms: -1 means the producer's own timestamps were kept
                <> W.int64 0 -- log_start_offset: we never delete old records
          else
            pure $
              W.int32 index
                <> W.int16 unknownTopicOrPartition
                <> W.int64 (-1) -- base_offset
                <> W.int64 (-1) -- log_append_time_ms
                <> W.int64 (-1) -- log_start_offset
      pure $
        result
          <> W.compactArrayLength 0 -- no per-record errors
          <> W.compactString Nothing -- error_message
          <> W.emptyTaggedFields

-- | Appends the batches to the partition's log, numbered to follow on from
-- what's already there, and returns the offset of the first new record.
append :: MVar () -> FilePath -> ByteString -> Int32 -> Maybe ByteString -> IO Int64
append appendLock logDirectory name index records = withMVar appendLock $ \() -> do
  let directory = logDirectory </> (BC.unpack name ++ "-" ++ show index)
      path = directory </> logFileName
  createDirectoryIfMissing True directory
  exists <- doesFileExist path
  baseOffset <- if exists then B.readFile path >>= evaluate . nextOffset else pure 0
  mapM_ (\batches -> B.appendFile path (withBaseOffset batches baseOffset)) records
  pure baseOffset

-- | The topics in the request, as (name, [(partition index, record batches)]).
parseTopics :: R.Reader [(ByteString, [(Int32, Maybe ByteString)])]
parseTopics = do
  _transactionalId <- R.compactString
  _acks <- R.int16
  _timeoutMs <- R.int32
  R.compactArray $ do
    name <- fromMaybe B.empty <$> R.compactString
    partitions <- R.compactArray $ do
      index <- R.int32
      records <- R.compactBytes
      R.skipTaggedFields
      pure (index, records)
    R.skipTaggedFields
    pure (name, partitions)
