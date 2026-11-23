import java.nio.file.Files
import java.nio.file.Path
import java.nio.file.StandardOpenOption

/** Produce (key 0, version 11): appends the record batches a producer sends to the partitions' logs. */
object Produce {
    private const val NO_ERROR = 0
    private const val UNKNOWN_TOPIC_OR_PARTITION = 3

    private class PartitionData(val index: Int, val records: ByteArray?)
    private class TopicData(val name: String, val partitions: List<PartitionData>)

    private val appendLock = Any()

    fun respond(request: Request, metadata: ClusterMetadata, logDirectory: Path): ByteArray {
        val body = request.body
        body.compactString() // transactional_id
        body.int16() // acks
        body.int32() // timeout_ms
        val topics = parseTopics(body)

        return WireWriter()
            .compactArray(topics) { topic ->
                compactString(topic.name)
                compactArray(topic.partitions) {
                    writePartitionResult(metadata.topicNamed(topic.name), topic.name, it, logDirectory)
                }
                emptyTaggedFields()
            }
            .int32(0) // throttle_time_ms
            .emptyTaggedFields()
            .toByteArray()
    }

    private fun WireWriter.writePartitionResult(
        topic: ClusterMetadata.Topic?, topicName: String, partition: PartitionData, logDirectory: Path,
    ) {
        if (topic?.partition(partition.index) == null) {
            int32(partition.index)
            int16(UNKNOWN_TOPIC_OR_PARTITION)
            int64(-1) // base_offset
            int64(-1) // log_append_time_ms
            int64(-1) // log_start_offset
        } else {
            val baseOffset = append(logDirectory, topicName, partition)
            int32(partition.index)
            int16(NO_ERROR)
            int64(baseOffset)
            int64(-1) // log_append_time_ms: -1 means the producer's own timestamps were kept
            int64(0) // log_start_offset: we never delete old records
        }
        unsignedVarint(1) // no per-record errors
        compactString(null) // error_message
        emptyTaggedFields()
    }

    /**
     * Appends the batches to the partition's log, numbered to follow on from
     * what's already there, and returns the offset of the first new record.
     */
    private fun append(logDirectory: Path, topicName: String, partition: PartitionData): Long = synchronized(appendLock) {
        val directory = logDirectory.resolve("$topicName-${partition.index}")
        val log = directory.resolve("00000000000000000000.log")
        Files.createDirectories(directory)
        val baseOffset = if (Files.isRegularFile(log)) RecordBatches.nextOffset(Files.readAllBytes(log)) else 0L
        partition.records?.let {
            Files.write(log, RecordBatches.withBaseOffset(it, baseOffset), StandardOpenOption.CREATE, StandardOpenOption.APPEND)
        }
        baseOffset
    }

    private fun parseTopics(body: WireReader): List<TopicData> = List(maxOf(body.compactArrayLength(), 0)) {
        val name = body.compactString().orEmpty()
        val partitions = List(maxOf(body.compactArrayLength(), 0)) {
            val index = body.int32()
            val records = body.compactBytes()
            body.skipTaggedFields()
            PartitionData(index, records)
        }
        body.skipTaggedFields()
        TopicData(name, partitions)
    }
}
