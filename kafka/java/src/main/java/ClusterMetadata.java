import java.io.IOException;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.Comparator;
import java.util.HexFormat;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/**
 * What the cluster knows about its topics, read from the __cluster_metadata log.
 * That log is a series of record batches, and each record's value is one
 * metadata change: a topic was created, a partition was assigned, and so on.
 * The schemas live in Kafka's source, under metadata/src/main/resources/common/metadata.
 */
final class ClusterMetadata {
    private static final int TOPIC_RECORD = 2;
    private static final int PARTITION_RECORD = 3;

    record Partition(int index, int leader, int leaderEpoch, List<Integer> replicas, List<Integer> inSyncReplicas) { }

    static final class Topic {
        final String name;
        final byte[] id;
        final List<Partition> partitions = new ArrayList<>();

        Topic(String name, byte[] id) {
            this.name = name;
            this.id = id;
        }

        Partition partition(int index) {
            return partitions.stream().filter(partition -> partition.index() == index).findFirst().orElse(null);
        }
    }

    private final Map<String, Topic> topicsByName = new LinkedHashMap<>();
    private final Map<String, Topic> topicsById = new LinkedHashMap<>();

    /** A missing log just means a cluster with no topics yet. */
    static ClusterMetadata load(Path logDirectory) throws IOException {
        ClusterMetadata metadata = new ClusterMetadata();
        Path log = logDirectory.resolve("__cluster_metadata-0").resolve("00000000000000000000.log");
        if (Files.isRegularFile(log)) {
            metadata.read(Files.readAllBytes(log));
        }
        return metadata;
    }

    Topic topicNamed(String name) {
        return topicsByName.get(name);
    }

    Topic topicWithId(byte[] id) {
        return topicsById.get(HexFormat.of().formatHex(id));
    }

    private void read(byte[] log) {
        List<byte[]> partitionRecords = new ArrayList<>();
        for (RecordBatches.Record record : RecordBatches.records(log)) {
            if (record.value() == null || record.value().length < 3) {
                continue;
            }
            WireReader value = new WireReader(record.value());
            value.int8(); // frame version
            int type = value.int8();
            value.int8(); // record version
            if (type == TOPIC_RECORD) {
                String name = value.compactString();
                Topic topic = new Topic(name, value.uuid());
                topicsByName.put(name, topic);
                topicsById.put(HexFormat.of().formatHex(topic.id), topic);
            } else if (type == PARTITION_RECORD) {
                partitionRecords.add(record.value());
            }
        }
        // Partitions name their topic by ID, so they're matched up once every topic is known.
        partitionRecords.forEach(this::addPartition);
        topicsByName.values().forEach(topic -> topic.partitions.sort(Comparator.comparingInt(Partition::index)));
    }

    private void addPartition(byte[] value) {
        WireReader reader = new WireReader(value);
        reader.int8(); // frame version
        reader.int8(); // type
        reader.int8(); // record version
        int index = reader.int32();
        byte[] topicId = reader.uuid();
        List<Integer> replicas = int32Array(reader);
        List<Integer> inSyncReplicas = int32Array(reader);
        int32Array(reader); // replicas being removed
        int32Array(reader); // replicas being added
        int leader = reader.int32();
        int leaderEpoch = reader.int32();

        Topic topic = topicWithId(topicId);
        if (topic != null) {
            topic.partitions.add(new Partition(index, leader, leaderEpoch, replicas, inSyncReplicas));
        }
    }

    private static List<Integer> int32Array(WireReader reader) {
        int count = reader.compactArrayLength();
        List<Integer> values = new ArrayList<>();
        for (int i = 0; i < count; i++) {
            values.add(reader.int32());
        }
        return values;
    }
}
