# frozen_string_literal: true

require_relative "wire"

# ApiVersions (key 18): tells clients which APIs we support and in which versions.
module ApiVersions
  UNSUPPORTED_VERSION = 35

  # [api key, min version, max version]
  SUPPORTED = [
    [0, 0, 11], # Produce
    [1, 0, 16], # Fetch
    [18, 0, 4], # ApiVersions
    [75, 0, 0] # DescribeTopicPartitions
  ].freeze

  module_function

  # Response body, version 4. A client asking in a version we don't speak
  # still gets the full list, alongside the error, so it can retry in one we do.
  def respond(request)
    version_supported = (0..4).cover?(request.api_version)
    body = WireWriter.new.int16(version_supported ? 0 : UNSUPPORTED_VERSION)
    body.compact_array(SUPPORTED) do |api_key, min_version, max_version|
      body.int16(api_key).int16(min_version).int16(max_version).empty_tagged_fields
    end
    body.int32(0) # throttle_time_ms
        .empty_tagged_fields
        .to_s
  end
end
