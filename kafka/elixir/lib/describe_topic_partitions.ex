defmodule DescribeTopicPartitions do
  @moduledoc "DescribeTopicPartitions (key 75, version 0): the partitions of each topic asked about."

  import WireWriter

  @no_error 0
  @unknown_topic_or_partition 3
  @no_topic_id <<0::128>>

  def respond(%{body: body}, metadata) do
    {names, _rest} =
      WireReader.compact_array(body, fn binary ->
        {name, binary} = WireReader.compact_string(binary)
        {name, WireReader.skip_tagged_fields(binary)}
      end)

    # The rest of the request is a partition limit and a paging cursor. We answer everything in one go.
    # The response lists topics alphabetically.
    names = Enum.sort(names)

    [
      # throttle_time_ms
      int32(0),
      compact_array(names, &write_topic(&1, ClusterMetadata.topic_named(metadata, &1))),
      # next_cursor: null, since there's no next page
      int8(-1),
      empty_tagged_fields()
    ]
  end

  defp write_topic(name, nil) do
    [
      int16(@unknown_topic_or_partition),
      compact_string(name),
      uuid(@no_topic_id),
      # is_internal
      bool(false),
      compact_array([], & &1),
      # topic_authorized_operations
      int32(0),
      empty_tagged_fields()
    ]
  end

  defp write_topic(name, topic) do
    [
      int16(@no_error),
      compact_string(name),
      uuid(topic.id),
      # is_internal
      bool(false),
      compact_array(topic.partitions, &write_partition/1),
      # topic_authorized_operations
      int32(0),
      empty_tagged_fields()
    ]
  end

  defp write_partition(partition) do
    [
      int16(@no_error),
      int32(partition.index),
      int32(partition.leader),
      int32(partition.leader_epoch),
      compact_int32_array(partition.replicas),
      compact_int32_array(partition.in_sync_replicas),
      # eligible leader replicas
      compact_int32_array([]),
      # last known eligible leader replicas
      compact_int32_array([]),
      # offline replicas
      compact_int32_array([]),
      empty_tagged_fields()
    ]
  end
end
