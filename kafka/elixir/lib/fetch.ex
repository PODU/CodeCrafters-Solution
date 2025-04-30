defmodule Fetch do
  @moduledoc "Fetch (key 1, version 16): hands back what's stored in the partitions a consumer asks for."

  import WireWriter

  @no_error 0
  @unknown_topic_id 100

  def respond(%{body: body}, metadata, log_directory) do
    topics = parse_topics(body)

    [
      # throttle_time_ms
      int32(0),
      int16(@no_error),
      # session_id: we don't do fetch sessions
      int32(0),
      compact_array(topics, fn {topic_id, partitions} ->
        topic = ClusterMetadata.topic_with_id(metadata, topic_id)

        [
          uuid(topic_id),
          compact_array(partitions, &write_partition(topic, &1, log_directory)),
          empty_tagged_fields()
        ]
      end),
      empty_tagged_fields()
    ]
  end

  defp write_partition(nil, index, _log_directory) do
    [
      int32(index),
      int16(@unknown_topic_id),
      # high watermark, last stable offset, log start offset
      int64(-1),
      int64(-1),
      int64(-1),
      # no aborted transactions
      compact_array([], & &1),
      # preferred read replica
      int32(-1),
      compact_bytes(<<>>),
      empty_tagged_fields()
    ]
  end

  defp write_partition(topic, index, log_directory) do
    # The log on disk already holds whole record batches, in exactly the format
    # the response wants, so they're sent back byte for byte.
    log = Path.join([log_directory, "#{topic.name}-#{index}", ClusterMetadata.log_file_name()])

    records =
      case File.read(log) do
        {:ok, records} -> records
        {:error, _reason} -> <<>>
      end

    high_watermark = RecordBatches.next_offset(records)

    [
      int32(index),
      int16(@no_error),
      int64(high_watermark),
      # last stable offset: no transactions here, so the same
      int64(high_watermark),
      # log start offset
      int64(0),
      # no aborted transactions
      compact_array([], & &1),
      # preferred read replica: none, read from us
      int32(-1),
      compact_bytes(records),
      empty_tagged_fields()
    ]
  end

  # Returns [{topic_id, [partition index]}].
  defp parse_topics(body) do
    <<_max_wait_ms::32, _min_bytes::32, _max_bytes::32, _isolation_level::8, _session_id::32,
      _session_epoch::32, rest::binary>> = body

    {topics, _rest} = WireReader.compact_array(rest, &parse_topic/1)
    # Forgotten topics and the rack ID follow. They don't affect what we send back.
    topics
  end

  defp parse_topic(binary) do
    {topic_id, binary} = WireReader.uuid(binary)
    {partitions, binary} = WireReader.compact_array(binary, &parse_partition/1)
    {{topic_id, partitions}, WireReader.skip_tagged_fields(binary)}
  end

  defp parse_partition(binary) do
    # index, current_leader_epoch, fetch_offset, last_fetched_epoch, log_start_offset, partition_max_bytes
    <<index::signed-big-32, _current_leader_epoch::32, _fetch_offset::64, _last_fetched_epoch::32,
      _log_start_offset::64, _partition_max_bytes::32, rest::binary>> = binary

    {index, WireReader.skip_tagged_fields(rest)}
  end
end
