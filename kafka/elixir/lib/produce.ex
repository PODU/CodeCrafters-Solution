defmodule Produce do
  @moduledoc "Produce (key 0, version 11): appends the record batches a producer sends to the partitions' logs."

  import WireWriter

  @no_error 0
  @unknown_topic_or_partition 3

  def respond(%{body: body}, metadata, log_directory) do
    {_transactional_id, rest} = WireReader.compact_string(body)
    <<_acks::16, _timeout_ms::32, rest::binary>> = rest
    {topics, _rest} = WireReader.compact_array(rest, &parse_topic/1)

    [
      compact_array(topics, fn {name, partitions} ->
        known = ClusterMetadata.topic_named(metadata, name)

        [
          compact_string(name),
          compact_array(partitions, fn {index, records} ->
            exists = known != nil and ClusterMetadata.Topic.partition(known, index) != nil
            write_partition(exists, name, index, records, log_directory)
          end),
          empty_tagged_fields()
        ]
      end),
      # throttle_time_ms
      int32(0),
      empty_tagged_fields()
    ]
  end

  defp write_partition(exists, name, index, records, log_directory) do
    result =
      if exists do
        base_offset = append(log_directory, name, index, records)
        # log_append_time_ms -1 means the producer's own timestamps were kept;
        # log_start_offset is 0 since we never delete old records.
        [int32(index), int16(@no_error), int64(base_offset), int64(-1), int64(0)]
      else
        # base_offset, log_append_time_ms, log_start_offset
        [int32(index), int16(@unknown_topic_or_partition), int64(-1), int64(-1), int64(-1)]
      end

    # no per-record errors, then a null error_message
    [result, compact_array([], & &1), compact_string(nil), empty_tagged_fields()]
  end

  # Appends the batches to the partition's log, numbered to follow on from
  # what's already there, and returns the offset of the first new record.
  defp append(log_directory, name, index, records) do
    Produce.AppendLock.run(fn ->
      directory = Path.join(log_directory, "#{name}-#{index}")
      log = Path.join(directory, ClusterMetadata.log_file_name())
      File.mkdir_p!(directory)

      base_offset =
        case File.read(log) do
          {:ok, data} -> RecordBatches.next_offset(data)
          {:error, _reason} -> 0
        end

      if records != nil do
        File.write!(log, RecordBatches.with_base_offset(records, base_offset), [:append, :binary])
      end

      base_offset
    end)
  end

  defp parse_topic(binary) do
    {name, binary} = WireReader.compact_string(binary)
    {partitions, binary} = WireReader.compact_array(binary, &parse_partition/1)
    {{name, partitions}, WireReader.skip_tagged_fields(binary)}
  end

  defp parse_partition(binary) do
    {index, binary} = WireReader.int32(binary)
    {records, binary} = WireReader.compact_bytes(binary)
    {{index, records}, WireReader.skip_tagged_fields(binary)}
  end
end

defmodule Produce.AppendLock do
  @moduledoc """
  Serializes log appends, so concurrent producers never get the same offsets.
  The work runs inside this one process; errors are handed back to the caller.
  """

  use Agent

  def start_link(_opts), do: Agent.start_link(fn -> nil end, name: __MODULE__)

  def run(fun) do
    case Agent.get(__MODULE__, fn _state -> safely(fun) end, :infinity) do
      {:ok, result} -> result
      {:error, exception, stacktrace} -> reraise exception, stacktrace
    end
  end

  defp safely(fun) do
    {:ok, fun.()}
  rescue
    exception -> {:error, exception, __STACKTRACE__}
  end
end
