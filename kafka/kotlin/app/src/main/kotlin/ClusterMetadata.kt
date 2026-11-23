import java.nio.file.Files
import java.nio.file.Path

/**
 * What the cluster knows about its topics, read from the __cluster_metadata log.
 * That log is a series of record batches, and each record's value is one
 * metadata change: a topic was created, a partition was assigned, and so on.
 * The schemas live in Kafka's source, under metadata/src/main/resources/common/metadata.
 */
class ClusterMetadata private constructor() {
    class Partition(val index: Int, val leader: Int, val leaderEpoch: Int, val replicas: List<Int>, val inSyncReplicas: List<Int>)

    class Topic(val name: String, val id: ByteArray) {
        val partitions = mutableListOf<Partition>()
        fun partition(index: Int): Partition? = partitions.firstOrNull { it.index == index }
    }

    private val topicsByName = LinkedHashMap<String, Topic>()
    private val topicsById = LinkedHashMap<String, Topic>()

    fun topicNamed(name: String): Topic? = topicsByName[name]
    fun topicWithId(id: ByteArray): Topic? = topicsById[id.toHex()]

    private fun read(log: ByteArray) {
        val partitionRecords = mutableListOf<ByteArray>()
        for (record in RecordBatches.records(log)) {
            val value = record.value
            if (value == null || value.size < 3) continue
            val reader = WireReader(value)
            reader.int8() // frame version
            val type = reader.int8().toInt()
            reader.int8() // record version
            when (type) {
                TOPIC_RECORD -> {
                    val name = reader.compactString() ?: continue
                    val topic = Topic(name, reader.uuid())
                    topicsByName[name] = topic
                    topicsById[topic.id.toHex()] = topic
                }
                PARTITION_RECORD -> partitionRecords += value
            }
        }
        // Partitions name their topic by ID, so they're matched up once every topic is known.
        partitionRecords.forEach(::addPartition)
        topicsByName.values.forEach { topic -> topic.partitions.sortBy { it.index } }
    }

    private fun addPartition(value: ByteArray) {
        val reader = WireReader(value)
        reader.int8() // frame version
        reader.int8() // type
        reader.int8() // record version
        val index = reader.int32()
        val topicId = reader.uuid()
        val replicas = int32Array(reader)
        val inSyncReplicas = int32Array(reader)
        int32Array(reader) // replicas being removed
        int32Array(reader) // replicas being added
        val leader = reader.int32()
        val leaderEpoch = reader.int32()
        topicWithId(topicId)?.partitions?.add(Partition(index, leader, leaderEpoch, replicas, inSyncReplicas))
    }

    companion object {
        private const val TOPIC_RECORD = 2
        private const val PARTITION_RECORD = 3

        /** A missing log just means a cluster with no topics yet. */
        fun load(logDirectory: Path): ClusterMetadata {
            val metadata = ClusterMetadata()
            val log = logDirectory.resolve("__cluster_metadata-0").resolve("00000000000000000000.log")
            if (Files.isRegularFile(log)) metadata.read(Files.readAllBytes(log))
            return metadata
        }

        private fun int32Array(reader: WireReader): List<Int> =
            List(maxOf(reader.compactArrayLength(), 0)) { reader.int32() }

        private fun ByteArray.toHex(): String = joinToString("") { "%02x".format(it) }
    }
}
