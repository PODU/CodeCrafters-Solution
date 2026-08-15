import java.util.List;

/** ApiVersions (key 18): tells clients which APIs we support and in which versions. */
final class ApiVersions {
    private static final short UNSUPPORTED_VERSION = 35;

    private record Supported(short apiKey, int minVersion, int maxVersion) { }

    private static final List<Supported> SUPPORTED = List.of(
            new Supported(Broker.API_PRODUCE, 0, 11),
            new Supported(Broker.API_FETCH, 0, 16),
            new Supported(Broker.API_VERSIONS, 0, 4),
            new Supported(Broker.API_DESCRIBE_TOPIC_PARTITIONS, 0, 0));

    private ApiVersions() { }

    /**
     * Response body, version 4. A client asking in a version we don't speak
     * still gets the full list, alongside the error, so it can retry in one we do.
     */
    static byte[] respond(Broker.Request request) {
        boolean versionSupported = request.apiVersion() >= 0 && request.apiVersion() <= 4;
        WireWriter body = new WireWriter().int16(versionSupported ? 0 : UNSUPPORTED_VERSION);
        body.compactArray(SUPPORTED, api -> body
                .int16(api.apiKey())
                .int16(api.minVersion())
                .int16(api.maxVersion())
                .emptyTaggedFields());
        return body.int32(0) // throttle_time_ms
                .emptyTaggedFields()
                .toByteArray();
    }
}
