"""ApiVersions (key 18): tells clients which APIs we support and in which versions."""

from . import api_keys
from .wire import WireWriter

UNSUPPORTED_VERSION = 35

SUPPORTED = [
    (api_keys.PRODUCE, 0, 11),
    (api_keys.FETCH, 0, 16),
    (api_keys.API_VERSIONS, 0, 4),
    (api_keys.DESCRIBE_TOPIC_PARTITIONS, 0, 0),
]


def respond(request) -> bytes:
    """Response body, version 4. A client asking in a version we don't speak
    still gets the full list, alongside the error, so it can retry in one we do."""
    ok = 0 <= request.api_version <= 4
    body = WireWriter().int16(0 if ok else UNSUPPORTED_VERSION)
    body.compact_array(SUPPORTED, lambda api: body
                       .int16(api[0])
                       .int16(api[1])
                       .int16(api[2])
                       .empty_tagged_fields())
    return (body.int32(0)  # throttle_time_ms
            .empty_tagged_fields()
            .to_bytes())
