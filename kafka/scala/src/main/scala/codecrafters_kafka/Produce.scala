package codecrafters_kafka

import java.nio.file.{Files, Path, StandardOpenOption}

// Produce, key 0, v11.
object Produce:
  private val NoError = 0
  private val UnknownTopicOrPartition = 3

  private final case class PartitionData(index: Int, records: Option[Array[Byte]])
  private final case class TopicData(name: String, partitions: Vector[PartitionData])

  private val appendLock = new Object

  def respond(request: Request, metadata: ClusterMetadata, logDirectory: Path): Array[Byte] =
    val body = request.body
    body.compactString() // transactional_id
    body.int16() // acks
    body.int32() // timeout_ms
    val topics = parseTopics(body)

    val response = WireWriter()
    response.compactArray(topics) { topic =>
      response.compactString(topic.name)
      response.compactArray(topic.partitions) { partition =>
        writePartitionResult(response, metadata.topicNamed(topic.name), topic.name, partition, logDirectory)
      }
      response.emptyTaggedFields()
    }
    response
      .int32(0) // throttle_time_ms
      .emptyTaggedFields()
      .toByteArray

  private def writePartitionResult(response: WireWriter, topic: Option[ClusterMetadata.Topic], topicName: String,
                                   partition: PartitionData, logDirectory: Path): Unit =
    if topic.flatMap(_.partition(partition.index)).isEmpty then
      response
        .int32(partition.index)
        .int16(UnknownTopicOrPartition)
        .int64(-1) // base_offset
        .int64(-1) // log_append_time_ms
        .int64(-1) // log_start_offset
    else
      val baseOffset = append(logDirectory, topicName, partition)
      response
        .int32(partition.index)
        .int16(NoError)
        .int64(baseOffset)
        .int64(-1) // log_append_time_ms: -1 means the producer's own timestamps were kept
        .int64(0) // log_start_offset: we never delete old records
    response
      .unsignedVarint(1) // no per-record errors
      .compactString(None) // error_message
      .emptyTaggedFields()

  // Renumbers the batches to follow what's already in the log; returns the first new offset.
  private def append(logDirectory: Path, topicName: String, partition: PartitionData): Long =
    appendLock.synchronized {
      val directory = logDirectory.resolve(s"$topicName-${partition.index}")
      val log = directory.resolve("00000000000000000000.log")
      Files.createDirectories(directory)
      val baseOffset = if Files.isRegularFile(log) then RecordBatches.nextOffset(Files.readAllBytes(log)) else 0L
      partition.records.foreach { records =>
        Files.write(log, RecordBatches.withBaseOffset(records, baseOffset),
          StandardOpenOption.CREATE, StandardOpenOption.APPEND)
      }
      baseOffset
    }

  private def parseTopics(body: WireReader): Vector[TopicData] =
    body.compactArray {
      val name = body.compactString().getOrElse("")
      val partitions = body.compactArray {
        val index = body.int32()
        val records = body.compactBytes()
        body.skipTaggedFields()
        PartitionData(index, records)
      }
      body.skipTaggedFields()
      TopicData(name, partitions)
    }
