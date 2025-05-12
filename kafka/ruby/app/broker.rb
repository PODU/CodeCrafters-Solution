# frozen_string_literal: true

require "socket"
require_relative "api_versions"
require_relative "cluster_metadata"
require_relative "describe_topic_partitions"
require_relative "fetch"
require_relative "produce"
require_relative "wire"

# Listens for clients and answers their requests. Each connection gets its own
# thread, and requests on one connection are answered in order.
class Broker
  API_PRODUCE = 0
  API_FETCH = 1
  API_VERSIONS = 18
  API_DESCRIBE_TOPIC_PARTITIONS = 75

  # Every request starts with this header (version 2), then the API's own body.
  Request = Struct.new(:api_key, :api_version, :correlation_id, :client_id, :body)

  def initialize(port, log_directory)
    @port = port
    @log_directory = log_directory
  end

  def run
    # Ruby sets SO_REUSEADDR on server sockets, so a quick restart doesn't trip over the old socket.
    server = TCPServer.new(@port)
    loop do
      client = server.accept
      Thread.new(client) { |socket| serve(socket) }
    end
  end

  private

  def serve(socket)
    loop do
      size = read_exactly(socket, 4)&.unpack1("l>")
      break if size.nil? # the client hung up between requests, which is how connections normally end

      message = read_exactly(socket, size)
      raise WireError, "connection closed mid-request" if message.nil?

      response = respond(parse_header(message))
      socket.write([response.bytesize].pack("l>"), response)
    end
  rescue StandardError => e
    warn "Dropping a connection: #{e.class}: #{e.message}"
  ensure
    socket.close
  end

  def read_exactly(socket, count)
    raise WireError, "negative message size #{count}" if count.negative?

    data = socket.read(count)
    data.nil? || data.bytesize < count ? nil : data
  end

  def parse_header(message)
    reader = WireReader.new(message)
    api_key = reader.int16
    api_version = reader.int16
    correlation_id = reader.int32
    client_id = reader.nullable_string
    reader.skip_tagged_fields
    Request.new(api_key, api_version, correlation_id, client_id, reader)
  end

  # The response without its size prefix: the response header, then the body.
  def respond(request)
    response = WireWriter.new.int32(request.correlation_id)
    case request.api_key
    # ApiVersions always uses the old response header with no tagged fields, so
    # that even a client that doesn't know which versions we speak can read it.
    when API_VERSIONS
      response.bytes(ApiVersions.respond(request))
    when API_DESCRIBE_TOPIC_PARTITIONS
      response.empty_tagged_fields
              .bytes(DescribeTopicPartitions.respond(request, ClusterMetadata.load(@log_directory)))
    when API_FETCH
      response.empty_tagged_fields
              .bytes(Fetch.respond(request, ClusterMetadata.load(@log_directory), @log_directory))
    when API_PRODUCE
      response.empty_tagged_fields
              .bytes(Produce.respond(request, ClusterMetadata.load(@log_directory), @log_directory))
    else
      raise WireError, "unsupported API key #{request.api_key}"
    end
    response.to_s
  end
end
