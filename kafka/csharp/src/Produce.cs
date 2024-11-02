/// <summary>Produce (key 0, version 11): appends the record batches a producer sends to the partitions' logs.</summary>
static class Produce
{
    private const short NoError = 0;
    private const short CorruptMessage = 2;
    private const short UnknownTopicOrPartition = 3;

    private static readonly object AppendLock = new();

    private record PartitionData(int Index, byte[]? Records);

    private record TopicData(string Name, List<PartitionData> Partitions);

    public static byte[] Respond(Request request, ClusterMetadata metadata, string logDirectory)
    {
        WireReader body = request.Body;
        body.CompactString(); // transactional_id
        body.Int16(); // acks
        body.Int32(); // timeout_ms
        List<TopicData> topics = ParseTopics(body);

        var response = new WireWriter();
        response.UnsignedVarint(topics.Count + 1);
        foreach (TopicData topic in topics)
        {
            response.CompactString(topic.Name);
            response.UnsignedVarint(topic.Partitions.Count + 1);
            foreach (PartitionData partition in topic.Partitions)
            {
                WritePartitionResult(response, metadata.TopicNamed(topic.Name), topic.Name, partition, logDirectory);
            }
            response.EmptyTaggedFields();
        }
        return response.Int32(0) // throttle_time_ms
            .EmptyTaggedFields()
            .ToArray();
    }

    private static void WritePartitionResult(WireWriter response, ClusterMetadata.Topic? topic, string topicName,
                                             PartitionData partition, string logDirectory)
    {
        short error = topic?.PartitionAt(partition.Index) == null ? UnknownTopicOrPartition
            : partition.Records != null && !RecordBatches.AreWholeBatches(partition.Records) ? CorruptMessage
            : NoError;
        if (error != NoError)
        {
            response.Int32(partition.Index)
                .Int16(error)
                .Int64(-1) // base_offset
                .Int64(-1) // log_append_time_ms
                .Int64(-1); // log_start_offset
        }
        else
        {
            response.Int32(partition.Index)
                .Int16(NoError)
                .Int64(Append(logDirectory, topicName, partition))
                .Int64(-1) // log_append_time_ms: -1 means the producer's own timestamps were kept
                .Int64(0); // log_start_offset: we never delete old records
        }
        response.UnsignedVarint(1) // no per-record errors
            .CompactString(null) // error_message
            .EmptyTaggedFields();
    }

    /// <summary>
    /// Appends the batches to the partition's log, numbered to follow on from
    /// what's already there, and returns the offset of the first new record.
    /// </summary>
    private static long Append(string logDirectory, string topicName, PartitionData partition)
    {
        lock (AppendLock)
        {
            string directory = Path.Combine(logDirectory, $"{topicName}-{partition.Index}");
            string log = Path.Combine(directory, "00000000000000000000.log");
            Directory.CreateDirectory(directory);
            long baseOffset = File.Exists(log) ? RecordBatches.NextOffset(File.ReadAllBytes(log)) : 0;
            if (partition.Records != null)
            {
                using var file = new FileStream(log, FileMode.Append, FileAccess.Write);
                file.Write(RecordBatches.WithBaseOffset(partition.Records, baseOffset));
            }
            return baseOffset;
        }
    }

    private static List<TopicData> ParseTopics(WireReader body)
    {
        var topics = new List<TopicData>();
        int topicCount = body.CompactArrayLength();
        for (int t = 0; t < topicCount; t++)
        {
            string name = body.CompactString() ?? "";
            var partitions = new List<PartitionData>();
            int partitionCount = body.CompactArrayLength();
            for (int p = 0; p < partitionCount; p++)
            {
                int index = body.Int32();
                byte[]? records = body.CompactBytes();
                body.SkipTaggedFields();
                partitions.Add(new PartitionData(index, records));
            }
            body.SkipTaggedFields();
            topics.Add(new TopicData(name, partitions));
        }
        return topics;
    }
}
