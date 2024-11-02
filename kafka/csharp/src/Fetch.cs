/// <summary>Fetch (key 1, version 16): hands back what's stored in the partitions a consumer asks for.</summary>
static class Fetch
{
    private const short NoError = 0;
    private const short OffsetOutOfRange = 1;
    private const short UnknownTopicOrPartition = 3;
    private const short UnknownTopicId = 100;

    private record PartitionRequest(int Index, long FetchOffset, int MaxBytes);

    private record TopicRequest(byte[] TopicId, List<PartitionRequest> Partitions);

    public static byte[] Respond(Request request, ClusterMetadata metadata, string logDirectory)
    {
        (int maxBytes, List<TopicRequest> topics) = ParseTopics(request.Body);
        // What's left of max_bytes for the whole response, shared by the partitions in order.
        int bytesLeft = maxBytes;

        var response = new WireWriter()
            .Int32(0) // throttle_time_ms
            .Int16(NoError)
            .Int32(0); // session_id: we don't do fetch sessions
        response.UnsignedVarint(topics.Count + 1);
        foreach (TopicRequest topicRequest in topics)
        {
            ClusterMetadata.Topic? topic = metadata.TopicWithId(topicRequest.TopicId);
            response.Uuid(topicRequest.TopicId);
            response.UnsignedVarint(topicRequest.Partitions.Count + 1);
            foreach (PartitionRequest partition in topicRequest.Partitions)
            {
                bytesLeft -= WritePartition(response, topic, partition, logDirectory, bytesLeft, bytesLeft == maxBytes);
            }
            response.EmptyTaggedFields();
        }
        return response.EmptyTaggedFields().ToArray();
    }

    /// <summary>Writes one partition's result and returns how many record bytes it carried.</summary>
    private static int WritePartition(WireWriter response, ClusterMetadata.Topic? topic, PartitionRequest partition,
                                      string logDirectory, int bytesLeft, bool firstRecords)
    {
        string log = topic == null ? "" : Path.Combine(logDirectory, $"{topic.Name}-{partition.Index}", "00000000000000000000.log");
        byte[] stored = File.Exists(log) ? File.ReadAllBytes(log) : [];
        long highWatermark = RecordBatches.NextOffset(stored);
        short error = topic == null ? UnknownTopicId
            : topic.PartitionAt(partition.Index) == null ? UnknownTopicOrPartition
            : partition.FetchOffset < 0 || partition.FetchOffset > highWatermark ? OffsetOutOfRange
            : NoError;
        if (error != NoError)
        {
            response.Int32(partition.Index)
                .Int16(error)
                .Int64(-1).Int64(-1).Int64(-1) // high watermark, last stable offset, log start offset
                .UnsignedVarint(1) // no aborted transactions
                .Int32(-1) // preferred read replica
                .CompactBytes([])
                .EmptyTaggedFields();
            return 0;
        }

        // The log on disk already holds whole record batches, in exactly the format
        // the response wants, so the ones asked for are sent back byte for byte.
        // Only the response's first records may go over the limit, as in Kafka.
        byte[] records = RecordBatches.From(stored, partition.FetchOffset,
                                            Math.Min(partition.MaxBytes, bytesLeft), firstRecords);
        response.Int32(partition.Index)
            .Int16(NoError)
            .Int64(highWatermark)
            .Int64(highWatermark) // last stable offset: no transactions here, so the same
            .Int64(0) // log start offset
            .UnsignedVarint(1) // no aborted transactions
            .Int32(-1) // preferred read replica: none, read from us
            .CompactBytes(records)
            .EmptyTaggedFields();
        return records.Length;
    }

    private static (int MaxBytes, List<TopicRequest> Topics) ParseTopics(WireReader body)
    {
        body.Int32(); // max_wait_ms
        body.Int32(); // min_bytes
        int maxBytes = body.Int32();
        body.Int8(); // isolation_level
        body.Int32(); // session_id
        body.Int32(); // session_epoch

        var topics = new List<TopicRequest>();
        int topicCount = body.CompactArrayLength();
        for (int t = 0; t < topicCount; t++)
        {
            byte[] topicId = body.Uuid();
            var partitions = new List<PartitionRequest>();
            int partitionCount = body.CompactArrayLength();
            for (int p = 0; p < partitionCount; p++)
            {
                int index = body.Int32();
                body.Int32(); // current_leader_epoch
                long fetchOffset = body.Int64();
                body.Int32(); // last_fetched_epoch
                body.Int64(); // log_start_offset
                int partitionMaxBytes = body.Int32();
                body.SkipTaggedFields();
                partitions.Add(new PartitionRequest(index, fetchOffset, partitionMaxBytes));
            }
            body.SkipTaggedFields();
            topics.Add(new TopicRequest(topicId, partitions));
        }
        // Forgotten topics and the rack ID follow. They don't affect what we send back.
        return (maxBytes, topics);
    }
}
