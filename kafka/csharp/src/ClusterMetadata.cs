/// <summary>
/// What the cluster knows about its topics, read from the __cluster_metadata log.
/// That log is a series of record batches, and each record's value is one
/// metadata change: a topic was created, a partition was assigned, and so on.
/// The schemas live in Kafka's source, under metadata/src/main/resources/common/metadata.
/// </summary>
sealed class ClusterMetadata
{
    private const int TopicRecord = 2;
    private const int PartitionRecord = 3;

    public record Partition(int Index, int Leader, int LeaderEpoch, List<int> Replicas, List<int> InSyncReplicas);

    public sealed class Topic(string name, byte[] id)
    {
        public string Name { get; } = name;
        public byte[] Id { get; } = id;
        public List<Partition> Partitions { get; } = [];

        public Partition? PartitionAt(int index) => Partitions.Find(p => p.Index == index);
    }

    private readonly Dictionary<string, Topic> _topicsByName = new();
    private readonly Dictionary<string, Topic> _topicsById = new();

    /// <summary>A missing log just means a cluster with no topics yet.</summary>
    public static ClusterMetadata Load(string logDirectory)
    {
        var metadata = new ClusterMetadata();
        string log = Path.Combine(logDirectory, "__cluster_metadata-0", "00000000000000000000.log");
        if (File.Exists(log))
        {
            metadata.Read(File.ReadAllBytes(log));
        }
        return metadata;
    }

    public Topic? TopicNamed(string name) => _topicsByName.GetValueOrDefault(name);

    public Topic? TopicWithId(byte[] id) => _topicsById.GetValueOrDefault(Convert.ToHexString(id));

    private void Read(byte[] log)
    {
        var partitionRecords = new List<byte[]>();
        foreach (RecordBatches.Record record in RecordBatches.Records(log))
        {
            if (record.Value == null || record.Value.Length < 3)
            {
                continue;
            }
            var value = new WireReader(record.Value);
            value.Int8(); // frame version
            int type = value.Int8();
            value.Int8(); // record version
            if (type == TopicRecord)
            {
                string name = value.CompactString() ?? "";
                var topic = new Topic(name, value.Uuid());
                _topicsByName[name] = topic;
                _topicsById[Convert.ToHexString(topic.Id)] = topic;
            }
            else if (type == PartitionRecord)
            {
                partitionRecords.Add(record.Value);
            }
        }
        // Partitions name their topic by ID, so they're matched up once every topic is known.
        partitionRecords.ForEach(AddPartition);
        foreach (Topic topic in _topicsByName.Values)
        {
            topic.Partitions.Sort((a, b) => a.Index.CompareTo(b.Index));
        }
    }

    private void AddPartition(byte[] value)
    {
        var reader = new WireReader(value);
        reader.Int8(); // frame version
        reader.Int8(); // type
        reader.Int8(); // record version
        int index = reader.Int32();
        byte[] topicId = reader.Uuid();
        List<int> replicas = Int32Array(reader);
        List<int> inSyncReplicas = Int32Array(reader);
        Int32Array(reader); // replicas being removed
        Int32Array(reader); // replicas being added
        int leader = reader.Int32();
        int leaderEpoch = reader.Int32();

        TopicWithId(topicId)?.Partitions.Add(new Partition(index, leader, leaderEpoch, replicas, inSyncReplicas));
    }

    private static List<int> Int32Array(WireReader reader)
    {
        int count = reader.CompactArrayLength();
        var values = new List<int>();
        for (int i = 0; i < count; i++)
        {
            values.Add(reader.Int32());
        }
        return values;
    }
}
