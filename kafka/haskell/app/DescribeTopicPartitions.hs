-- | DescribeTopicPartitions (key 75, version 0): the partitions of each topic asked about.
module DescribeTopicPartitions (respond) where

import qualified Data.ByteString as B
import Data.Int (Int16)
import Data.List (sort)
import Data.Maybe (fromMaybe)

import ClusterMetadata
import Request
import qualified WireReader as R
import qualified WireWriter as W

noError, unknownTopicOrPartition :: Int16
noError = 0
unknownTopicOrPartition = 3

respond :: Request -> ClusterMetadata -> Either String W.Builder
respond request metadata = do
  names <- R.evalReader (R.compactArray topicName') (requestBody request)
  -- The rest of the request is a partition limit and a paging cursor. We answer everything in one go.
  pure $
    W.int32 0 -- throttle_time_ms
      <> W.compactArray (\name -> writeTopic name (topicNamed metadata name)) (sort names) -- alphabetically
      <> W.int8 (-1) -- next_cursor: null, since there's no next page
      <> W.emptyTaggedFields
  where
    topicName' = do
      name <- R.compactString
      R.skipTaggedFields
      pure (fromMaybe B.empty name)

writeTopic :: B.ByteString -> Maybe Topic -> W.Builder
writeTopic name topic =
  W.int16 (maybe unknownTopicOrPartition (const noError) topic)
    <> W.compactString (Just name)
    <> W.uuid (maybe (B.replicate 16 0) topicId topic)
    <> W.bool False -- is_internal
    <> W.compactArray writePartition (maybe [] topicPartitions topic)
    <> W.int32 0 -- topic_authorized_operations
    <> W.emptyTaggedFields

writePartition :: Partition -> W.Builder
writePartition partition =
  W.int16 noError
    <> W.int32 (partitionIndex partition)
    <> W.int32 (partitionLeader partition)
    <> W.int32 (partitionLeaderEpoch partition)
    <> W.compactInt32Array (partitionReplicas partition)
    <> W.compactInt32Array (partitionInSyncReplicas partition)
    <> W.compactInt32Array [] -- eligible leader replicas
    <> W.compactInt32Array [] -- last known eligible leader replicas
    <> W.compactInt32Array [] -- offline replicas
    <> W.emptyTaggedFields
