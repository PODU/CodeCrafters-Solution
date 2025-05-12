# frozen_string_literal: true

require_relative "wire"

# Kafka's on-disk and on-the-wire RecordBatch format (magic version 2).
# A log file is just batches one after another, each starting with:
#
#   baseOffset int64, batchLength int32, partitionLeaderEpoch int32, magic int8,
#   crc int32, attributes int16, lastOffsetDelta int32, baseTimestamp int64,
#   maxTimestamp int64, producerId int64, producerEpoch int16, baseSequence int32,
#   recordCount int32, then the records.
#
# batchLength counts everything after itself, so a batch is batchLength + 12 bytes long.
module RecordBatches
  BASE_OFFSET_AND_LENGTH = 12
  LAST_OFFSET_DELTA_POSITION = 23
  RECORDS_POSITION = 61

  Record = Struct.new(:key, :value)

  module_function

  # Yields the start and end of each complete batch. A half-written batch at the end is skipped.
  def each_batch(log)
    position = 0
    while position + BASE_OFFSET_AND_LENGTH <= log.bytesize
      batch_length = log.byteslice(position + 8, 4).unpack1("l>")
      batch_end = position + BASE_OFFSET_AND_LENGTH + batch_length
      break if batch_length.negative? || batch_end > log.bytesize

      yield position, batch_end
      position = batch_end
    end
  end

  # Every record in every batch of a log.
  def records(log)
    records = []
    each_batch(log) do |position, batch_end|
      raise WireError, "record batch at #{position} is too short" if batch_end < position + RECORDS_POSITION

      record_count = log.byteslice(position + RECORDS_POSITION - 4, 4).unpack1("l>")
      reader = WireReader.new(log, position + RECORDS_POSITION, batch_end)
      record_count.times { records << read_record(reader) }
    end
    records
  end

  # A record: length, attributes, timestamp and offset deltas, key, value, and headers, mostly as varints.
  def read_record(reader)
    length = reader.varint
    finish = reader.position + length
    reader.int8 # attributes
    reader.varlong # timestamp delta
    reader.varint # offset delta
    key_length = reader.varint
    key = key_length.negative? ? nil : reader.bytes(key_length)
    value_length = reader.varint
    value = value_length.negative? ? nil : reader.bytes(value_length)
    reader.position = finish # headers, which we don't need
    Record.new(key, value)
  end

  # The offset the next appended record will get: one past the last record already in the log.
  def next_offset(log)
    next_offset = 0
    each_batch(log) do |position, batch_end|
      break if batch_end < position + LAST_OFFSET_DELTA_POSITION + 4

      base_offset = log.byteslice(position, 8).unpack1("q>")
      last_offset_delta = log.byteslice(position + LAST_OFFSET_DELTA_POSITION, 4).unpack1("l>")
      next_offset = base_offset + last_offset_delta + 1
    end
    next_offset
  end

  # Copies the batches with their base offsets moved to start at first_offset.
  # The CRC only covers bytes from the attributes onwards, so it stays valid.
  def with_base_offset(batches, first_offset)
    copy = batches.b
    offset = first_offset
    each_batch(copy) do |position, batch_end|
      break if batch_end < position + LAST_OFFSET_DELTA_POSITION + 4

      last_offset_delta = copy.byteslice(position + LAST_OFFSET_DELTA_POSITION, 4).unpack1("l>")
      copy.bytesplice(position, 8, [offset].pack("q>"))
      offset += last_offset_delta + 1
    end
    copy
  end
end
