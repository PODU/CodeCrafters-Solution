/** ApiVersions (key 18): tells clients which APIs we support and in which versions. */
object ApiVersions {
    private const val UNSUPPORTED_VERSION = 35

    private class Supported(val apiKey: Short, val minVersion: Int, val maxVersion: Int)

    private val SUPPORTED = listOf(
        Supported(API_PRODUCE, 0, 11),
        Supported(API_FETCH, 0, 16),
        Supported(API_VERSIONS, 0, 4),
        Supported(API_DESCRIBE_TOPIC_PARTITIONS, 0, 0),
    )

    /**
     * Response body, version 4. A client asking in a version we don't speak
     * still gets the full list, alongside the error, so it can retry in one we do.
     */
    fun respond(request: Request): ByteArray {
        val supported = request.apiVersion in 0..4
        return WireWriter()
            .int16(if (supported) 0 else UNSUPPORTED_VERSION)
            .compactArray(SUPPORTED) { api ->
                int16(api.apiKey).int16(api.minVersion).int16(api.maxVersion).emptyTaggedFields()
            }
            .int32(0) // throttle_time_ms
            .emptyTaggedFields()
            .toByteArray()
    }
}
