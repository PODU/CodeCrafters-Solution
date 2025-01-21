-- | What the cluster knows about its topics, read from the __cluster_metadata log.
-- That log is a series of record batches, and each record's value is one
-- metadata change: a topic was created, a partition was assigned, and so on.
-- The schemas live in Kafka's source, under metadata/src/main/resources/common/metadata.
module ClusterMetadata
  ( ClusterMetadata
  , Topic (..)
  , Partition (..)
  , load
  , topicNamed
  , topicWithId
  , topicPartition
  , logFileName
  ) where

import Data.ByteString (ByteString)
import qualified Data.ByteString as B
import Data.Int (Int32)
import Data.List (find, foldl', sortOn)
import Data.Map.Strict (Map)
import qualified Data.Map.Strict as Map
import Data.Maybe (fromMaybe)
import System.Directory (doesFileExist)
import System.FilePath ((</>))

import RecordBatches (Record (..), records)
import qualified WireReader as R

data Partition = Partition
  { partitionIndex :: Int32
  , partitionLeader :: Int32
  , partitionLeaderEpoch :: Int32
  , partitionReplicas :: [Int32]
  , partitionInSyncReplicas :: [Int32]
  }

data Topic = Topic
  { topicName :: ByteString
  , topicId :: ByteString
  , topicPartitions :: [Partition]
  }

data ClusterMetadata = ClusterMetadata
  { topicsByName :: Map ByteString Topic
  , topicsById :: Map ByteString Topic
  }

logFileName :: FilePath
logFileName = "00000000000000000000.log"

topicRecordType, partitionRecordType :: Int
topicRecordType = 2
partitionRecordType = 3

-- | A missing log just means a cluster with no topics yet.
load :: FilePath -> IO (Either String ClusterMetadata)
load logDirectory = do
  let path = logDirectory </> "__cluster_metadata-0" </> logFileName
  exists <- doesFileExist path
  if exists then parse <$> B.readFile path else pure (Right (ClusterMetadata Map.empty Map.empty))

topicNamed :: ClusterMetadata -> ByteString -> Maybe Topic
topicNamed metadata name = Map.lookup name (topicsByName metadata)

topicWithId :: ClusterMetadata -> ByteString -> Maybe Topic
topicWithId metadata topic = Map.lookup topic (topicsById metadata)

topicPartition :: Topic -> Int32 -> Maybe Partition
topicPartition topic index = find ((== index) . partitionIndex) (topicPartitions topic)

parse :: ByteString -> Either String ClusterMetadata
parse logBytes = do
  allRecords <- records logBytes
  -- Each value starts with a frame version, a record type and a record version.
  let values = [value | Record {recordValue = Just value} <- allRecords, B.length value >= 3]
      ofType recordType = [B.drop 3 value | value <- values, fromIntegral (B.index value 1) == recordType]
  topics <- mapM (R.evalReader topicRecord) (ofType topicRecordType)
  partitions <- mapM (R.evalReader partitionRecord) (ofType partitionRecordType)
  -- Partitions name their topic by ID, so they're matched up once every topic is known.
  let addPartition byId (topic, partition) =
        Map.adjust (\t -> t {topicPartitions = partition : topicPartitions t}) topic byId
      sortPartitions t = t {topicPartitions = sortOn partitionIndex (topicPartitions t)}
      byId =
        Map.map sortPartitions $
          foldl' addPartition (Map.fromList [(topicId t, t) | t <- topics]) partitions
  pure
    ClusterMetadata
      { topicsByName = Map.fromList [(topicName t, t) | t <- Map.elems byId]
      , topicsById = byId
      }

topicRecord :: R.Reader Topic
topicRecord = do
  name <- R.compactString
  topic <- R.uuid
  pure (Topic (fromMaybe B.empty name) topic [])

partitionRecord :: R.Reader (ByteString, Partition)
partitionRecord = do
  index <- R.int32
  topic <- R.uuid
  replicas <- R.int32Array
  inSyncReplicas <- R.int32Array
  _removingReplicas <- R.int32Array
  _addingReplicas <- R.int32Array
  leader <- R.int32
  leaderEpoch <- R.int32
  pure (topic, Partition index leader leaderEpoch replicas inSyncReplicas)
