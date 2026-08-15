import java.io.IOException;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.StandardOpenOption;
import java.util.ArrayList;
import java.util.List;

/** Produce (key 0, version 11): appends the record batches a producer sends to the partitions' logs. */
final class Produce {
    private static final short NO_ERROR = 0;
    private static final short UNKNOWN_TOPIC_OR_PARTITION = 3;

    private record PartitionData(int index, byte[] records) { }

    private record TopicData(String name, List<PartitionData> partitions) { }

    private Produce() { }

    static byte[] respond(Broker.Request request, ClusterMetadata metadata, Path logDirectory) throws IOException {
        WireReader body = request.body();
        body.compactString(); // transactional_id
        body.int16(); // acks
        body.int32(); // timeout_ms
        List<TopicData> topics = parseTopics(body);

        WireWriter response = new WireWriter();
        response.unsignedVarint(topics.size() + 1);
        for (TopicData topic : topics) {
            response.compactString(topic.name());
            response.unsignedVarint(topic.partitions().size() + 1);
            for (PartitionData partition : topic.partitions()) {
                writePartitionResult(response, metadata.topicNamed(topic.name()), topic.name(), partition, logDirectory);
            }
            response.emptyTaggedFields();
        }
        return response.int32(0) // throttle_time_ms
                .emptyTaggedFields()
                .toByteArray();
    }

    private static void writePartitionResult(WireWriter response, ClusterMetadata.Topic topic, String topicName,
                                             PartitionData partition, Path logDirectory) throws IOException {
        if (topic == null || topic.partition(partition.index()) == null) {
            response.int32(partition.index())
                    .int16(UNKNOWN_TOPIC_OR_PARTITION)
                    .int64(-1) // base_offset
                    .int64(-1) // log_append_time_ms
                    .int64(-1); // log_start_offset
        } else {
            long baseOffset = append(logDirectory, topicName, partition);
            response.int32(partition.index())
                    .int16(NO_ERROR)
                    .int64(baseOffset)
                    .int64(-1) // log_append_time_ms: -1 means the producer's own timestamps were kept
                    .int64(0); // log_start_offset: we never delete old records
        }
        response.unsignedVarint(1) // no per-record errors
                .compactString(null) // error_message
                .emptyTaggedFields();
    }

    /**
     * Appends the batches to the partition's log, numbered to follow on from
     * what's already there, and returns the offset of the first new record.
     */
    private static synchronized long append(Path logDirectory, String topicName, PartitionData partition) throws IOException {
        Path directory = logDirectory.resolve(topicName + "-" + partition.index());
        Path log = directory.resolve("00000000000000000000.log");
        Files.createDirectories(directory);
        long baseOffset = Files.isRegularFile(log) ? RecordBatches.nextOffset(Files.readAllBytes(log)) : 0;
        if (partition.records() != null) {
            Files.write(log, RecordBatches.withBaseOffset(partition.records(), baseOffset),
                    StandardOpenOption.CREATE, StandardOpenOption.APPEND);
        }
        return baseOffset;
    }

    private static List<TopicData> parseTopics(WireReader body) {
        List<TopicData> topics = new ArrayList<>();
        int topicCount = body.compactArrayLength();
        for (int t = 0; t < topicCount; t++) {
            String name = body.compactString();
            List<PartitionData> partitions = new ArrayList<>();
            int partitionCount = body.compactArrayLength();
            for (int p = 0; p < partitionCount; p++) {
                int index = body.int32();
                byte[] records = body.compactBytes();
                body.skipTaggedFields();
                partitions.add(new PartitionData(index, records));
            }
            body.skipTaggedFields();
            topics.add(new TopicData(name, partitions));
        }
        return topics;
    }
}
