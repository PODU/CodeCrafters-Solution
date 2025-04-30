defmodule ClusterMetadata do
  @moduledoc """
  What the cluster knows about its topics, read from the __cluster_metadata log.
  That log is a series of record batches, and each record's value is one
  metadata change: a topic was created, a partition was assigned, and so on.
  The schemas live in Kafka's source, under metadata/src/main/resources/common/metadata.
  """

  @log_file_name "00000000000000000000.log"
  @topic_record 2
  @partition_record 3

  defmodule Partition do
    defstruct [:index, :leader, :leader_epoch, replicas: [], in_sync_replicas: []]
  end

  defmodule Topic do
    defstruct [:name, :id, partitions: []]

    def partition(%__MODULE__{partitions: partitions}, index),
      do: Enum.find(partitions, &(&1.index == index))
  end

  defstruct topics_by_name: %{}, topics_by_id: %{}

  def log_file_name, do: @log_file_name

  @doc "A missing log just means a cluster with no topics yet."
  def load(log_directory) do
    path = Path.join([log_directory, "__cluster_metadata-0", @log_file_name])

    case File.read(path) do
      {:ok, log} -> parse(log)
      {:error, _reason} -> %ClusterMetadata{}
    end
  end

  def topic_named(%ClusterMetadata{topics_by_name: topics}, name), do: Map.get(topics, name)
  def topic_with_id(%ClusterMetadata{topics_by_id: topics}, id), do: Map.get(topics, id)

  defp parse(log) do
    values =
      for %RecordBatches.Record{value: value} <- RecordBatches.records(log),
          is_binary(value) and byte_size(value) >= 3,
          do: value

    # Each value starts with a frame version, a record type and a record version.
    topics =
      for <<_frame_version, @topic_record, _version, data::binary>> <- values, into: %{} do
        {name, data} = WireReader.compact_string(data)
        {id, _rest} = WireReader.uuid(data)
        {id, %Topic{name: name, id: id}}
      end

    # Partitions name their topic by ID, so they're matched up once every topic is known.
    partitions = for <<_frame_version, @partition_record, _version, data::binary>> <- values, do: parse_partition(data)

    topics_by_id =
      partitions
      |> Enum.reduce(topics, fn {topic_id, partition}, topics ->
        case topics do
          %{^topic_id => topic} -> Map.put(topics, topic_id, %{topic | partitions: [partition | topic.partitions]})
          _unknown_topic -> topics
        end
      end)
      |> Map.new(fn {id, topic} -> {id, %{topic | partitions: Enum.sort_by(topic.partitions, & &1.index)}} end)

    %ClusterMetadata{
      topics_by_id: topics_by_id,
      topics_by_name: Map.new(topics_by_id, fn {_id, topic} -> {topic.name, topic} end)
    }
  end

  defp parse_partition(data) do
    {index, data} = WireReader.int32(data)
    {topic_id, data} = WireReader.uuid(data)
    {replicas, data} = WireReader.int32_array(data)
    {in_sync_replicas, data} = WireReader.int32_array(data)
    {_removing_replicas, data} = WireReader.int32_array(data)
    {_adding_replicas, data} = WireReader.int32_array(data)
    {leader, data} = WireReader.int32(data)
    {leader_epoch, _rest} = WireReader.int32(data)

    {topic_id,
     %Partition{
       index: index,
       leader: leader,
       leader_epoch: leader_epoch,
       replicas: replicas,
       in_sync_replicas: in_sync_replicas
     }}
  end
end
