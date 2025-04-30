defmodule RecordBatches do
  @moduledoc """
  Kafka's on-disk and on-the-wire RecordBatch format (magic version 2).
  A log file is just batches one after another, each starting with:

      baseOffset int64, batchLength int32, partitionLeaderEpoch int32, magic int8,
      crc int32, attributes int16, lastOffsetDelta int32, baseTimestamp int64,
      maxTimestamp int64, producerId int64, producerEpoch int16, baseSequence int32,
      recordCount int32, then the records.

  batchLength counts everything after itself, so a batch is batchLength + 12 bytes long.
  """

  # partitionLeaderEpoch + magic + crc + attributes: what sits between batchLength and lastOffsetDelta.
  @before_last_offset_delta 4 + 1 + 4 + 2
  # Everything between batchLength and recordCount.
  @before_record_count 4 + 1 + 4 + 2 + 4 + 8 + 8 + 8 + 2 + 4

  defmodule Record do
    defstruct [:key, :value]
  end

  @doc "Splits a log into its complete batches. A half-written batch at the end is left out."
  def batches(log), do: split(log, [])

  defp split(<<_base_offset::64, length::signed-big-32, _::binary>> = log, batches)
       when length >= 0 and byte_size(log) >= 12 + length do
    <<batch::binary-size(12 + length), rest::binary>> = log
    split(rest, [batch | batches])
  end

  defp split(_rest, batches), do: Enum.reverse(batches)

  @doc "Every record in every batch of a log."
  def records(log), do: Enum.flat_map(batches(log), &batch_records/1)

  defp batch_records(
         <<_base_offset::64, _length::32, _::binary-size(@before_record_count),
           count::signed-big-32, records::binary>>
       ) do
    {records, _rest} = read_records(records, max(count, 0), [])
    records
  end

  defp read_records(rest, 0, records), do: {Enum.reverse(records), rest}

  defp read_records(binary, count, records) do
    {record, rest} = read_record(binary)
    read_records(rest, count - 1, [record | records])
  end

  # A record: length, attributes, timestamp and offset deltas, key, value, and headers, mostly as varints.
  defp read_record(binary) do
    {length, binary} = WireReader.varint(binary)
    <<record::binary-size(length), rest::binary>> = binary
    {_attributes, record} = WireReader.int8(record)
    {_timestamp_delta, record} = WireReader.varlong(record)
    {_offset_delta, record} = WireReader.varint(record)
    {key, record} = varint_bytes(record)
    {value, _headers} = varint_bytes(record)
    {%Record{key: key, value: value}, rest}
  end

  defp varint_bytes(binary) do
    case WireReader.varint(binary) do
      {length, rest} when length < 0 ->
        {nil, rest}

      {length, rest} ->
        <<bytes::binary-size(length), rest::binary>> = rest
        {bytes, rest}
    end
  end

  @doc "The offset the next appended record will get: one past the last record already in the log."
  def next_offset(log) do
    Enum.reduce(batches(log), 0, fn
      <<base_offset::signed-big-64, _length::32, _::binary-size(@before_last_offset_delta),
        last_offset_delta::signed-big-32, _::binary>>,
      _next ->
        base_offset + last_offset_delta + 1

      _too_short, next ->
        next
    end)
  end

  @doc """
  Copies the batches with their base offsets moved to start at `first_offset`.
  The CRC only covers bytes from the attributes onwards, so it stays valid.
  """
  def with_base_offset(data, first_offset) do
    {batches, _next} =
      Enum.map_reduce(batches(data), first_offset, fn
        <<_base_offset::64, rest::binary>> = batch, offset ->
          case rest do
            <<_length::32, _::binary-size(@before_last_offset_delta), last_offset_delta::signed-big-32,
              _::binary>> ->
              {<<offset::signed-big-64, rest::binary>>, offset + last_offset_delta + 1}

            _too_short ->
              {batch, offset}
          end
      end)

    IO.iodata_to_binary(batches)
  end
end
