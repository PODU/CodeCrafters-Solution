# frozen_string_literal: true

require_relative "record_batches"
require_relative "wire"

# What the cluster knows about its topics, read from the __cluster_metadata log.
# That log is a series of record batches, and each record's value is one
# metadata change: a topic was created, a partition was assigned, and so on.
# The schemas live in Kafka's source, under metadata/src/main/resources/common/metadata.
class ClusterMetadata
  LOG_FILE_NAME = "00000000000000000000.log"
  TOPIC_RECORD = 2
  PARTITION_RECORD = 3

  Partition = Struct.new(:index, :leader, :leader_epoch, :replicas, :in_sync_replicas)

  Topic = Struct.new(:name, :id, :partitions) do
    def partition(index)
      partitions.find { |partition| partition.index == index }
    end
  end

  # A missing log just means a cluster with no topics yet.
  def self.load(log_directory)
    metadata = new
    log = File.join(log_directory, "__cluster_metadata-0", LOG_FILE_NAME)
    metadata.read(File.binread(log)) if File.file?(log)
    metadata
  end

  def initialize
    @topics_by_name = {}
    @topics_by_id = {}
  end

  def topic_named(name) = @topics_by_name[name]

  def topic_with_id(id) = @topics_by_id[id.b]

  def read(log)
    partition_records = []
    RecordBatches.records(log).each do |record|
      value = record.value
      next if value.nil? || value.bytesize < 3

      reader = WireReader.new(value)
      reader.int8 # frame version
      type = reader.int8
      reader.int8 # record version
      case type
      when TOPIC_RECORD
        name = reader.compact_string
        topic = Topic.new(name, reader.uuid, [])
        @topics_by_name[name] = topic
        @topics_by_id[topic.id] = topic
      when PARTITION_RECORD
        partition_records << value
      end
    end
    # Partitions name their topic by ID, so they're matched up once every topic is known.
    partition_records.each { |value| add_partition(value) }
    @topics_by_name.each_value { |topic| topic.partitions.sort_by!(&:index) }
  end

  private

  def add_partition(value)
    reader = WireReader.new(value)
    reader.int8 # frame version
    reader.int8 # type
    reader.int8 # record version
    index = reader.int32
    topic_id = reader.uuid
    replicas = int32_array(reader)
    in_sync_replicas = int32_array(reader)
    int32_array(reader) # replicas being removed
    int32_array(reader) # replicas being added
    leader = reader.int32
    leader_epoch = reader.int32

    @topics_by_id[topic_id]&.partitions&.push(Partition.new(index, leader, leader_epoch, replicas, in_sync_replicas))
  end

  def int32_array(reader)
    Array.new([reader.compact_array_length, 0].max) { reader.int32 }
  end
end
