package codecrafters_kafka

import java.nio.file.{Files, Path}

// Fetch, key 1, v16.
object Fetch:
  private val NoError = 0
  private val UnknownTopicId = 100

  private final case class PartitionRequest(index: Int, fetchOffset: Long)
  private final case class TopicRequest(topicId: Array[Byte], partitions: Vector[PartitionRequest])

  def respond(request: Request, metadata: ClusterMetadata, logDirectory: Path): Array[Byte] =
    val topics = parseTopics(request.body)
    val response = WireWriter()
      .int32(0) // throttle_time_ms
      .int16(NoError)
      .int32(0) // session_id: we don't do fetch sessions
    response.compactArray(topics) { topicRequest =>
      val topic = metadata.topicWithId(topicRequest.topicId)
      response.uuid(topicRequest.topicId)
      response.compactArray(topicRequest.partitions)(partition => writePartition(response, topic, partition, logDirectory))
      response.emptyTaggedFields()
    }
    response.emptyTaggedFields().toByteArray

  private def writePartition(response: WireWriter, topic: Option[ClusterMetadata.Topic],
                             partition: PartitionRequest, logDirectory: Path): Unit =
    topic match
      case None =>
        response
          .int32(partition.index)
          .int16(UnknownTopicId)
          .int64(-1).int64(-1).int64(-1) // high watermark, last stable offset, log start offset
          .unsignedVarint(1) // no aborted transactions
          .int32(-1) // preferred read replica
          .compactBytes(Some(Array.emptyByteArray))
          .emptyTaggedFields()
      case Some(topic) =>
        // The on-disk log is already in wire format, so send it as-is.
        val log = logDirectory.resolve(s"${topic.name}-${partition.index}").resolve("00000000000000000000.log")
        val records = if Files.isRegularFile(log) then Files.readAllBytes(log) else Array.emptyByteArray
        val highWatermark = RecordBatches.nextOffset(records)
        response
          .int32(partition.index)
          .int16(NoError)
          .int64(highWatermark)
          .int64(highWatermark) // last stable offset: no transactions here, so the same
          .int64(0) // log start offset
          .unsignedVarint(1) // no aborted transactions
          .int32(-1) // preferred read replica: none, read from us
          .compactBytes(Some(records))
          .emptyTaggedFields()

  private def parseTopics(body: WireReader): Vector[TopicRequest] =
    body.int32() // max_wait_ms
    body.int32() // min_bytes
    body.int32() // max_bytes
    body.int8() // isolation_level
    body.int32() // session_id
    body.int32() // session_epoch
    // forgotten_topics and rack_id come after; we don't need them.
    body.compactArray {
      val topicId = body.uuid()
      val partitions = body.compactArray {
        val index = body.int32()
        body.int32() // current_leader_epoch
        val fetchOffset = body.int64()
        body.int32() // last_fetched_epoch
        body.int64() // log_start_offset
        body.int32() // partition_max_bytes
        body.skipTaggedFields()
        PartitionRequest(index, fetchOffset)
      }
      body.skipTaggedFields()
      TopicRequest(topicId, partitions)
    }
