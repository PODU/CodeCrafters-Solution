# frozen_string_literal: true

require_relative "wire"

# DescribeTopicPartitions (key 75, version 0): the partitions of each topic asked about.
module DescribeTopicPartitions
  NO_ERROR = 0
  UNKNOWN_TOPIC_OR_PARTITION = 3
  NO_TOPIC_ID = ("\x00" * 16).b.freeze

  module_function

  def respond(request, metadata)
    body = request.body
    names = Array.new([body.compact_array_length, 0].max) do
      name = body.compact_string.to_s
      body.skip_tagged_fields
      name
    end
    # The rest of the request is a partition limit and a paging cursor. We answer everything in one go.
    names.sort! # the response lists topics alphabetically

    response = WireWriter.new.int32(0) # throttle_time_ms
    response.compact_array(names) { |name| write_topic(response, name, metadata.topic_named(name)) }
    response.int8(-1) # next_cursor: null, since there's no next page
            .empty_tagged_fields
            .to_s
  end

  def write_topic(response, name, topic)
    response.int16(topic.nil? ? UNKNOWN_TOPIC_OR_PARTITION : NO_ERROR)
            .compact_string(name)
            .uuid(topic.nil? ? NO_TOPIC_ID : topic.id)
            .bool(false) # is_internal
    response.compact_array(topic.nil? ? [] : topic.partitions) do |partition|
      response.int16(NO_ERROR)
              .int32(partition.index)
              .int32(partition.leader)
              .int32(partition.leader_epoch)
              .compact_int32_array(partition.replicas)
              .compact_int32_array(partition.in_sync_replicas)
              .compact_int32_array([]) # eligible leader replicas
              .compact_int32_array([]) # last known eligible leader replicas
              .compact_int32_array([]) # offline replicas
              .empty_tagged_fields
    end
    response.int32(0) # topic_authorized_operations
            .empty_tagged_fields
  end
end
