defmodule ApiVersions do
  @moduledoc "ApiVersions (key 18): tells clients which APIs we support and in which versions."

  import WireWriter

  @unsupported_version 35

  # {api key, min version, max version}
  @supported [
    # Produce
    {0, 0, 11},
    # Fetch
    {1, 0, 16},
    # ApiVersions
    {18, 0, 4},
    # DescribeTopicPartitions
    {75, 0, 0}
  ]

  @doc """
  Response body, version 4. A client asking in a version we don't speak
  still gets the full list, alongside the error, so it can retry in one we do.
  """
  def respond(%{api_version: api_version}) do
    error_code = if api_version in 0..4, do: 0, else: @unsupported_version

    [
      int16(error_code),
      compact_array(@supported, fn {api_key, min_version, max_version} ->
        [int16(api_key), int16(min_version), int16(max_version), empty_tagged_fields()]
      end),
      # throttle_time_ms
      int32(0),
      empty_tagged_fields()
    ]
  end
end
