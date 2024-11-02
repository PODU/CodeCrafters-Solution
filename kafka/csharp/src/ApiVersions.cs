/// <summary>ApiVersions (key 18): tells clients which APIs we support and in which versions.</summary>
static class ApiVersions
{
    private const short UnsupportedVersion = 35;

    private record Supported(short ApiKey, short MinVersion, short MaxVersion);

    private static readonly Supported[] SupportedApis =
    [
        new(Broker.ApiProduce, 0, 11),
        new(Broker.ApiFetch, 0, 16),
        new(Broker.ApiVersionsKey, 0, 4),
        new(Broker.ApiDescribeTopicPartitions, 0, 0),
    ];

    /// <summary>
    /// Response body, version 4. A client asking in a version we don't speak
    /// still gets the full list, alongside the error, so it can retry in one we do.
    /// </summary>
    public static byte[] Respond(Request request)
    {
        bool versionSupported = request.ApiVersion is >= 0 and <= 4;
        var body = new WireWriter().Int16(versionSupported ? 0 : UnsupportedVersion);
        body.CompactArray(SupportedApis, api => body
            .Int16(api.ApiKey)
            .Int16(api.MinVersion)
            .Int16(api.MaxVersion)
            .EmptyTaggedFields());
        return body.Int32(0) // throttle_time_ms
            .EmptyTaggedFields()
            .ToArray();
    }
}
