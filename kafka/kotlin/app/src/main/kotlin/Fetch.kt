import java.nio.file.Files
import java.nio.file.Path

/** Fetch (key 1, version 16): hands back what's stored in the partitions a consumer asks for. */
object Fetch {
    private const val NO_ERROR = 0
    private const val UNKNOWN_TOPIC_ID = 100

    private class PartitionRequest(val index: Int, val fetchOffset: Long)
    private class TopicRequest(val topicId: ByteArray, val partitions: List<PartitionRequest>)

    fun respond(request: Request, metadata: ClusterMetadata, logDirectory: Path): ByteArray {
        val topics = parseTopics(request.body)
        return WireWriter()
            .int32(0) // throttle_time_ms
            .int16(NO_ERROR)
            .int32(0) // session_id: we don't do fetch sessions
            .compactArray(topics) { topicRequest ->
                val topic = metadata.topicWithId(topicRequest.topicId)
                uuid(topicRequest.topicId)
                compactArray(topicRequest.partitions) { writePartition(topic, it, logDirectory) }
                emptyTaggedFields()
            }
            .emptyTaggedFields()
            .toByteArray()
    }

    private fun WireWriter.writePartition(topic: ClusterMetadata.Topic?, partition: PartitionRequest, logDirectory: Path) {
        if (topic == null) {
            int32(partition.index)
            int16(UNKNOWN_TOPIC_ID)
            int64(-1).int64(-1).int64(-1) // high watermark, last stable offset, log start offset
            unsignedVarint(1) // no aborted transactions
            int32(-1) // preferred read replica
            compactBytes(ByteArray(0))
            emptyTaggedFields()
            return
        }
        // The log on disk already holds whole record batches, in exactly the format
        // the response wants, so they're sent back byte for byte.
        val log = logDirectory.resolve("${topic.name}-${partition.index}").resolve("00000000000000000000.log")
        val records = if (Files.isRegularFile(log)) Files.readAllBytes(log) else ByteArray(0)
        val highWatermark = RecordBatches.nextOffset(records)
        int32(partition.index)
        int16(NO_ERROR)
        int64(highWatermark)
        int64(highWatermark) // last stable offset: no transactions here, so the same
        int64(0) // log start offset
        unsignedVarint(1) // no aborted transactions
        int32(-1) // preferred read replica: none, read from us
        compactBytes(records)
        emptyTaggedFields()
    }

    private fun parseTopics(body: WireReader): List<TopicRequest> {
        body.int32() // max_wait_ms
        body.int32() // min_bytes
        body.int32() // max_bytes
        body.int8() // isolation_level
        body.int32() // session_id
        body.int32() // session_epoch
        // Forgotten topics and the rack ID follow the topics. They don't affect what we send back.
        return List(maxOf(body.compactArrayLength(), 0)) {
            val topicId = body.uuid()
            val partitions = List(maxOf(body.compactArrayLength(), 0)) {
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
    }
}
