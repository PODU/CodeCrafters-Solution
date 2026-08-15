import java.util.ArrayList;
import java.util.List;

/** DescribeTopicPartitions (key 75, version 0): the partitions of each topic asked about. */
final class DescribeTopicPartitions {
    private static final short NO_ERROR = 0;
    private static final short UNKNOWN_TOPIC_OR_PARTITION = 3;
    private static final byte[] NO_TOPIC_ID = new byte[16];

    private DescribeTopicPartitions() { }

    static byte[] respond(Broker.Request request, ClusterMetadata metadata) {
        WireReader body = request.body();
        List<String> names = new ArrayList<>();
        int count = body.compactArrayLength();
        for (int i = 0; i < count; i++) {
            names.add(body.compactString());
            body.skipTaggedFields();
        }
        // The rest of the request is a partition limit and a paging cursor. We answer everything in one go.
        names.sort(null); // the response lists topics alphabetically

        WireWriter response = new WireWriter().int32(0); // throttle_time_ms
        response.compactArray(names, name -> writeTopic(response, name, metadata.topicNamed(name)));
        return response
                .int8(-1) // next_cursor: null, since there's no next page
                .emptyTaggedFields()
                .toByteArray();
    }

    private static void writeTopic(WireWriter response, String name, ClusterMetadata.Topic topic) {
        response.int16(topic == null ? UNKNOWN_TOPIC_OR_PARTITION : NO_ERROR)
                .compactString(name)
                .uuid(topic == null ? NO_TOPIC_ID : topic.id)
                .bool(false); // is_internal
        List<ClusterMetadata.Partition> partitions = topic == null ? List.of() : topic.partitions;
        response.compactArray(partitions, partition -> response
                .int16(NO_ERROR)
                .int32(partition.index())
                .int32(partition.leader())
                .int32(partition.leaderEpoch())
                .compactInt32Array(partition.replicas())
                .compactInt32Array(partition.inSyncReplicas())
                .compactInt32Array(List.of()) // eligible leader replicas
                .compactInt32Array(List.of()) // last known eligible leader replicas
                .compactInt32Array(List.of()) // offline replicas
                .emptyTaggedFields());
        response.int32(0) // topic_authorized_operations
                .emptyTaggedFields();
    }
}
