import java.io.IOException;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.List;

/** Fetch (key 1, version 16): hands back what's stored in the partitions a consumer asks for. */
final class Fetch {
    private static final short NO_ERROR = 0;
    private static final short UNKNOWN_TOPIC_ID = 100;

    private record PartitionRequest(int index, long fetchOffset) { }

    private record TopicRequest(byte[] topicId, List<PartitionRequest> partitions) { }

    private Fetch() { }

    static byte[] respond(Broker.Request request, ClusterMetadata metadata, Path logDirectory) throws IOException {
        List<TopicRequest> topics = parseTopics(request.body());

        WireWriter response = new WireWriter()
                .int32(0) // throttle_time_ms
                .int16(NO_ERROR)
                .int32(0); // session_id: we don't do fetch sessions
        response.unsignedVarint(topics.size() + 1);
        for (TopicRequest topicRequest : topics) {
            ClusterMetadata.Topic topic = metadata.topicWithId(topicRequest.topicId());
            response.uuid(topicRequest.topicId());
            response.unsignedVarint(topicRequest.partitions().size() + 1);
            for (PartitionRequest partition : topicRequest.partitions()) {
                writePartition(response, topic, partition, logDirectory);
            }
            response.emptyTaggedFields();
        }
        return response.emptyTaggedFields().toByteArray();
    }

    private static void writePartition(WireWriter response, ClusterMetadata.Topic topic,
                                       PartitionRequest partition, Path logDirectory) throws IOException {
        if (topic == null) {
            response.int32(partition.index())
                    .int16(UNKNOWN_TOPIC_ID)
                    .int64(-1).int64(-1).int64(-1) // high watermark, last stable offset, log start offset
                    .unsignedVarint(1) // no aborted transactions
                    .int32(-1) // preferred read replica
                    .compactBytes(new byte[0])
                    .emptyTaggedFields();
            return;
        }

        // The log on disk already holds whole record batches, in exactly the format
        // the response wants, so they're sent back byte for byte.
        Path log = logDirectory.resolve(topic.name + "-" + partition.index()).resolve("00000000000000000000.log");
        byte[] records = Files.isRegularFile(log) ? Files.readAllBytes(log) : new byte[0];
        long highWatermark = RecordBatches.nextOffset(records);
        response.int32(partition.index())
                .int16(NO_ERROR)
                .int64(highWatermark)
                .int64(highWatermark) // last stable offset: no transactions here, so the same
                .int64(0) // log start offset
                .unsignedVarint(1) // no aborted transactions
                .int32(-1) // preferred read replica: none, read from us
                .compactBytes(records)
                .emptyTaggedFields();
    }

    private static List<TopicRequest> parseTopics(WireReader body) {
        body.int32(); // max_wait_ms
        body.int32(); // min_bytes
        body.int32(); // max_bytes
        body.int8(); // isolation_level
        body.int32(); // session_id
        body.int32(); // session_epoch

        List<TopicRequest> topics = new ArrayList<>();
        int topicCount = body.compactArrayLength();
        for (int t = 0; t < topicCount; t++) {
            byte[] topicId = body.uuid();
            List<PartitionRequest> partitions = new ArrayList<>();
            int partitionCount = body.compactArrayLength();
            for (int p = 0; p < partitionCount; p++) {
                int index = body.int32();
                body.int32(); // current_leader_epoch
                long fetchOffset = body.int64();
                body.int32(); // last_fetched_epoch
                body.int64(); // log_start_offset
                body.int32(); // partition_max_bytes
                body.skipTaggedFields();
                partitions.add(new PartitionRequest(index, fetchOffset));
            }
            body.skipTaggedFields();
            topics.add(new TopicRequest(topicId, partitions));
        }
        // Forgotten topics and the rack ID follow. They don't affect what we send back.
        return topics;
    }
}
