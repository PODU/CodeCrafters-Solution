/// <summary>DescribeTopicPartitions (key 75, version 0): the partitions of each topic asked about.</summary>
static class DescribeTopicPartitions
{
    private const short NoError = 0;
    private const short UnknownTopicOrPartition = 3;
    private static readonly byte[] NoTopicId = new byte[16];

    public static byte[] Respond(Request request, ClusterMetadata metadata)
    {
        WireReader body = request.Body;
        var names = new List<string>();
        int count = body.CompactArrayLength();
        for (int i = 0; i < count; i++)
        {
            names.Add(body.CompactString() ?? "");
            body.SkipTaggedFields();
        }
        // The rest of the request is a partition limit and a paging cursor. We answer everything in one go.
        names.Sort(string.CompareOrdinal); // the response lists topics alphabetically

        var response = new WireWriter().Int32(0); // throttle_time_ms
        response.CompactArray(names, name => WriteTopic(response, name, metadata.TopicNamed(name)));
        return response
            .Int8(-1) // next_cursor: null, since there's no next page
            .EmptyTaggedFields()
            .ToArray();
    }

    private static void WriteTopic(WireWriter response, string name, ClusterMetadata.Topic? topic)
    {
        response.Int16(topic == null ? UnknownTopicOrPartition : NoError)
            .CompactString(name)
            .Uuid(topic?.Id ?? NoTopicId)
            .Bool(false); // is_internal
        List<ClusterMetadata.Partition> partitions = topic?.Partitions ?? [];
        response.CompactArray(partitions, partition => response
            .Int16(NoError)
            .Int32(partition.Index)
            .Int32(partition.Leader)
            .Int32(partition.LeaderEpoch)
            .CompactInt32Array(partition.Replicas)
            .CompactInt32Array(partition.InSyncReplicas)
            .CompactInt32Array([]) // eligible leader replicas
            .CompactInt32Array([]) // last known eligible leader replicas
            .CompactInt32Array([]) // offline replicas
            .EmptyTaggedFields());
        response.Int32(0) // topic_authorized_operations
            .EmptyTaggedFields();
    }
}
