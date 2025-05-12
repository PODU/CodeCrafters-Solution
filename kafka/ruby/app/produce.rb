# frozen_string_literal: true

require "fileutils"
require_relative "cluster_metadata"
require_relative "record_batches"
require_relative "wire"

# Produce (key 0, version 11): appends the record batches a producer sends to the partitions' logs.
module Produce
  NO_ERROR = 0
  UNKNOWN_TOPIC_OR_PARTITION = 3

  # Appends are serialized so that concurrent producers never get the same offsets.
  APPEND_LOCK = Mutex.new

  PartitionData = Struct.new(:index, :records)
  TopicData = Struct.new(:name, :partitions)

  module_function

  def respond(request, metadata, log_directory)
    body = request.body
    body.compact_string # transactional_id
    body.int16 # acks
    body.int32 # timeout_ms
    topics = parse_topics(body)

    response = WireWriter.new
    response.unsigned_varint(topics.size + 1)
    topics.each do |topic|
      response.compact_string(topic.name)
      response.unsigned_varint(topic.partitions.size + 1)
      known = metadata.topic_named(topic.name)
      topic.partitions.each do |partition|
        exists = !known.nil? && !known.partition(partition.index).nil?
        write_partition_result(response, exists, topic.name, partition, log_directory)
      end
      response.empty_tagged_fields
    end
    response.int32(0) # throttle_time_ms
            .empty_tagged_fields
            .to_s
  end

  def write_partition_result(response, exists, topic_name, partition, log_directory)
    if exists
      base_offset = append(log_directory, topic_name, partition)
      response.int32(partition.index)
              .int16(NO_ERROR)
              .int64(base_offset)
              .int64(-1) # log_append_time_ms: -1 means the producer's own timestamps were kept
              .int64(0) # log_start_offset: we never delete old records
    else
      response.int32(partition.index)
              .int16(UNKNOWN_TOPIC_OR_PARTITION)
              .int64(-1) # base_offset
              .int64(-1) # log_append_time_ms
              .int64(-1) # log_start_offset
    end
    response.unsigned_varint(1) # no per-record errors
            .compact_string(nil) # error_message
            .empty_tagged_fields
  end

  # Appends the batches to the partition's log, numbered to follow on from
  # what's already there, and returns the offset of the first new record.
  def append(log_directory, topic_name, partition)
    APPEND_LOCK.synchronize do
      directory = File.join(log_directory, "#{topic_name}-#{partition.index}")
      log = File.join(directory, ClusterMetadata::LOG_FILE_NAME)
      FileUtils.mkdir_p(directory)
      base_offset = File.file?(log) ? RecordBatches.next_offset(File.binread(log)) : 0
      unless partition.records.nil?
        File.open(log, "ab") { |file| file.write(RecordBatches.with_base_offset(partition.records, base_offset)) }
      end
      base_offset
    end
  end

  def parse_topics(body)
    Array.new([body.compact_array_length, 0].max) do
      name = body.compact_string
      partitions = Array.new([body.compact_array_length, 0].max) do
        index = body.int32
        records = body.compact_bytes
        body.skip_tagged_fields
        PartitionData.new(index, records)
      end
      body.skip_tagged_fields
      TopicData.new(name, partitions)
    end
  end
end
