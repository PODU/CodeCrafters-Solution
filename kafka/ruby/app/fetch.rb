# frozen_string_literal: true

require_relative "cluster_metadata"
require_relative "record_batches"
require_relative "wire"

# Fetch (key 1, version 16): hands back what's stored in the partitions a consumer asks for.
module Fetch
  NO_ERROR = 0
  UNKNOWN_TOPIC_ID = 100

  PartitionRequest = Struct.new(:index, :fetch_offset)
  TopicRequest = Struct.new(:topic_id, :partitions)

  module_function

  def respond(request, metadata, log_directory)
    topics = parse_topics(request.body)

    response = WireWriter.new
                         .int32(0) # throttle_time_ms
                         .int16(NO_ERROR)
                         .int32(0) # session_id: we don't do fetch sessions
    response.unsigned_varint(topics.size + 1)
    topics.each do |topic_request|
      topic = metadata.topic_with_id(topic_request.topic_id)
      response.uuid(topic_request.topic_id)
      response.unsigned_varint(topic_request.partitions.size + 1)
      topic_request.partitions.each { |partition| write_partition(response, topic, partition, log_directory) }
      response.empty_tagged_fields
    end
    response.empty_tagged_fields.to_s
  end

  def write_partition(response, topic, partition, log_directory)
    if topic.nil?
      response.int32(partition.index)
              .int16(UNKNOWN_TOPIC_ID)
              .int64(-1).int64(-1).int64(-1) # high watermark, last stable offset, log start offset
              .unsigned_varint(1) # no aborted transactions
              .int32(-1) # preferred read replica
              .compact_bytes("".b)
              .empty_tagged_fields
      return
    end

    # The log on disk already holds whole record batches, in exactly the format
    # the response wants, so they're sent back byte for byte.
    log = File.join(log_directory, "#{topic.name}-#{partition.index}", ClusterMetadata::LOG_FILE_NAME)
    records = File.file?(log) ? File.binread(log) : "".b
    high_watermark = RecordBatches.next_offset(records)
    response.int32(partition.index)
            .int16(NO_ERROR)
            .int64(high_watermark)
            .int64(high_watermark) # last stable offset: no transactions here, so the same
            .int64(0) # log start offset
            .unsigned_varint(1) # no aborted transactions
            .int32(-1) # preferred read replica: none, read from us
            .compact_bytes(records)
            .empty_tagged_fields
  end

  def parse_topics(body)
    body.int32 # max_wait_ms
    body.int32 # min_bytes
    body.int32 # max_bytes
    body.int8 # isolation_level
    body.int32 # session_id
    body.int32 # session_epoch

    topics = Array.new([body.compact_array_length, 0].max) do
      topic_id = body.uuid
      partitions = Array.new([body.compact_array_length, 0].max) do
        index = body.int32
        body.int32 # current_leader_epoch
        fetch_offset = body.int64
        body.int32 # last_fetched_epoch
        body.int64 # log_start_offset
        body.int32 # partition_max_bytes
        body.skip_tagged_fields
        PartitionRequest.new(index, fetch_offset)
      end
      body.skip_tagged_fields
      TopicRequest.new(topic_id, partitions)
    end
    # Forgotten topics and the rack ID follow. They don't affect what we send back.
    topics
  end
end
