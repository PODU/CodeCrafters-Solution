-- | Kafka's on-disk and on-the-wire RecordBatch format (magic version 2).
-- A log file is just batches one after another, each starting with:
--
-- > baseOffset int64, batchLength int32, partitionLeaderEpoch int32, magic int8,
-- > crc int32, attributes int16, lastOffsetDelta int32, baseTimestamp int64,
-- > maxTimestamp int64, producerId int64, producerEpoch int16, baseSequence int32,
-- > recordCount int32, then the records.
--
-- batchLength counts everything after itself, so a batch is batchLength + 12 bytes long.
module RecordBatches
  ( Record (..)
  , batches
  , records
  , nextOffset
  , withBaseOffset
  ) where

import Control.Monad (replicateM)
import Data.ByteString (ByteString)
import qualified Data.ByteString as B
import Data.Int (Int64)
import Data.List (foldl')

import qualified WireReader as R
import qualified WireWriter as W

baseOffsetAndLength, lastOffsetDeltaPosition, recordsPosition :: Int
baseOffsetAndLength = 12
lastOffsetDeltaPosition = 23
recordsPosition = 61

data Record = Record
  { recordKey :: Maybe ByteString
  , recordValue :: Maybe ByteString
  }

-- | Splits a log into its complete batches. A half-written batch at the end is left out.
batches :: ByteString -> [ByteString]
batches logBytes
  | B.length logBytes < baseOffsetAndLength = []
  | batchLength < 0 || B.length logBytes < size = []
  | otherwise = batch : batches rest
  where
    batchLength = fromIntegral (R.beInt32At 8 logBytes) :: Int
    size = baseOffsetAndLength + batchLength
    (batch, rest) = B.splitAt size logBytes

records :: ByteString -> Either String [Record]
records logBytes = concat <$> mapM batchRecords (batches logBytes)

batchRecords :: ByteString -> Either String [Record]
batchRecords batch
  | B.length batch < recordsPosition = Left "record batch is too short"
  | otherwise = R.evalReader (replicateM (max 0 count) record) (B.drop recordsPosition batch)
  where
    count = fromIntegral (R.beInt32At (recordsPosition - 4) batch) :: Int

-- | A record: length, attributes, timestamp and offset deltas, key, value, and headers, mostly as varints.
record :: R.Reader Record
record = do
  len <- R.varint
  body <- R.bytes len
  either fail pure (R.evalReader fields body)
  where
    fields = do
      _attributes <- R.int8
      _timestampDelta <- R.varlong
      _offsetDelta <- R.varint
      key <- varintBytes
      value <- varintBytes
      -- The headers follow. We don't need them.
      pure (Record key value)
    varintBytes = do
      len <- R.varint
      if len < 0 then pure Nothing else Just <$> R.bytes len

-- | The offset the next appended record will get: one past the last record already in the log.
nextOffset :: ByteString -> Int64
nextOffset = foldl' step 0 . batches
  where
    step next batch
      | B.length batch < lastOffsetDeltaPosition + 4 = next
      | otherwise = R.beInt64At 0 batch + fromIntegral (R.beInt32At lastOffsetDeltaPosition batch) + 1

-- | Copies the batches with their base offsets moved to start at the given offset.
-- The CRC only covers bytes from the attributes onwards, so it stays valid.
withBaseOffset :: ByteString -> Int64 -> ByteString
withBaseOffset input firstOffset = B.concat (go firstOffset (batches input))
  where
    go _ [] = []
    go offset (batch : rest)
      | B.length batch < lastOffsetDeltaPosition + 4 = batch : go offset rest
      | otherwise =
          (W.toStrict (W.int64 offset) <> B.drop 8 batch)
            : go (offset + fromIntegral (R.beInt32At lastOffsetDeltaPosition batch) + 1) rest
