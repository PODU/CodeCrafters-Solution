package codecrafters_kafka

import java.nio.file.{Files, Path}
import java.util.HexFormat
import scala.collection.mutable

// Built from the __cluster_metadata log: record batches whose values are
// metadata changes (topic created, partition assigned, ...). Schemas are in
// Kafka's source under metadata/src/main/resources/common/metadata.
final class ClusterMetadata private (topicsByName: Map[String, ClusterMetadata.Topic]):
  private val topicsById = topicsByName.values.map(t => ClusterMetadata.hex(t.id) -> t).toMap

  def topicNamed(name: String): Option[ClusterMetadata.Topic] = topicsByName.get(name)
  def topicWithId(id: Array[Byte]): Option[ClusterMetadata.Topic] = topicsById.get(ClusterMetadata.hex(id))

object ClusterMetadata:
  private val TopicRecord = 2
  private val PartitionRecord = 3

  final case class Partition(index: Int, leader: Int, leaderEpoch: Int, replicas: Vector[Int], inSyncReplicas: Vector[Int])

  final case class Topic(name: String, id: Array[Byte], partitions: Vector[Partition]):
    def partition(index: Int): Option[Partition] = partitions.find(_.index == index)

  private def hex(id: Array[Byte]): String = HexFormat.of().formatHex(id)

  // A missing log just means no topics yet.
  def load(logDirectory: Path): ClusterMetadata =
    val log = logDirectory.resolve("__cluster_metadata-0").resolve("00000000000000000000.log")
    if Files.isRegularFile(log) then read(Files.readAllBytes(log)) else ClusterMetadata(Map.empty)

  private def read(log: Array[Byte]): ClusterMetadata =
    val topics = mutable.LinkedHashMap.empty[String, (String, Array[Byte])] // name -> (name, id)
    val partitions = mutable.ArrayBuffer.empty[(Array[Byte], Partition)] // topic id -> partition
    for record <- RecordBatches.records(log); value <- record.value if value.length >= 3 do
      val reader = WireReader(value)
      reader.int8() // frame version
      val recordType = reader.int8().toInt
      reader.int8() // record version
      recordType match
        case TopicRecord =>
          reader.compactString().foreach(name => topics(name) = (name, reader.uuid()))
        case PartitionRecord =>
          partitions += readPartition(reader)
        case _ =>
    // Partitions name their topic by ID, so they're matched up once every topic is known.
    val byTopicId = partitions.toVector.groupMap((id, _) => hex(id))(_._2)
    ClusterMetadata(topics.values.map { (name, id) =>
      name -> Topic(name, id, byTopicId.getOrElse(hex(id), Vector.empty).sortBy(_.index))
    }.toMap)

  private def readPartition(reader: WireReader): (Array[Byte], Partition) =
    val index = reader.int32()
    val topicId = reader.uuid()
    val replicas = reader.compactArray(reader.int32())
    val inSyncReplicas = reader.compactArray(reader.int32())
    reader.compactArray(reader.int32()) // replicas being removed
    reader.compactArray(reader.int32()) // replicas being added
    val leader = reader.int32()
    val leaderEpoch = reader.int32()
    (topicId, Partition(index, leader, leaderEpoch, replicas, inSyncReplicas))
