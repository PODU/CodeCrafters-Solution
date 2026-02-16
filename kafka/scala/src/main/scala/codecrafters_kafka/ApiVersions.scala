package codecrafters_kafka

// ApiVersions, key 18.
object ApiVersions:
  private val UnsupportedVersion = 35

  private final case class Supported(apiKey: Short, minVersion: Int, maxVersion: Int)

  private val SupportedApis = Vector(
    Supported(ApiKeys.Produce, 0, 11),
    Supported(ApiKeys.Fetch, 0, 16),
    Supported(ApiKeys.ApiVersions, 0, 4),
    Supported(ApiKeys.DescribeTopicPartitions, 0, 0),
  )

  // v4 body. An unsupported request version still gets the full list along
  // with the error, so the client can retry with one we speak.
  def respond(request: Request): Array[Byte] =
    val versionSupported = request.apiVersion >= 0 && request.apiVersion <= 4
    val body = WireWriter().int16(if versionSupported then 0 else UnsupportedVersion)
    body.compactArray(SupportedApis) { api =>
      body.int16(api.apiKey).int16(api.minVersion).int16(api.maxVersion).emptyTaggedFields()
    }
    body
      .int32(0) // throttle_time_ms
      .emptyTaggedFields()
      .toByteArray
