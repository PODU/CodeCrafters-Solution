/** DescribeTopicPartitions (key 75, version 0): the partitions of each topic asked about. */
object DescribeTopicPartitions {
    private const val NO_ERROR = 0
    private const val UNKNOWN_TOPIC_OR_PARTITION = 3
    private val NO_TOPIC_ID = ByteArray(16)

    fun respond(request: Request, metadata: ClusterMetadata): ByteArray {
        val body = request.body
        val names = List(maxOf(body.compactArrayLength(), 0)) {
            body.compactString().orEmpty().also { body.skipTaggedFields() }
        }.sorted() // the response lists topics alphabetically
        // The rest of the request is a partition limit and a paging cursor. We answer everything in one go.

        return WireWriter()
            .int32(0) // throttle_time_ms
            .compactArray(names) { name -> writeTopic(name, metadata.topicNamed(name)) }
            .int8(-1) // next_cursor: null, since there's no next page
            .emptyTaggedFields()
            .toByteArray()
    }

    private fun WireWriter.writeTopic(name: String, topic: ClusterMetadata.Topic?) {
        int16(if (topic == null) UNKNOWN_TOPIC_OR_PARTITION else NO_ERROR)
        compactString(name)
        uuid(topic?.id ?: NO_TOPIC_ID)
        bool(false) // is_internal
        compactArray(topic?.partitions ?: emptyList()) { partition ->
            int16(NO_ERROR)
            int32(partition.index)
            int32(partition.leader)
            int32(partition.leaderEpoch)
            compactInt32Array(partition.replicas)
            compactInt32Array(partition.inSyncReplicas)
            compactInt32Array(emptyList()) // eligible leader replicas
            compactInt32Array(emptyList()) // last known eligible leader replicas
            compactInt32Array(emptyList()) // offline replicas
            emptyTaggedFields()
        }
        int32(0) // topic_authorized_operations
        emptyTaggedFields()
    }
}
