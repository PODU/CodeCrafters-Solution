//! ApiVersions (key 18): tells clients which APIs we support and in which versions.

use crate::broker::{API_DESCRIBE_TOPIC_PARTITIONS, API_FETCH, API_PRODUCE, API_VERSIONS, Request};
use crate::wire::Writer;

const UNSUPPORTED_VERSION: i16 = 35;

/// (api key, min version, max version)
const SUPPORTED: [(i16, i16, i16); 4] = [
    (API_PRODUCE, 0, 11),
    (API_FETCH, 0, 16),
    (API_VERSIONS, 0, 4),
    (API_DESCRIBE_TOPIC_PARTITIONS, 0, 0),
];

/// Response body, version 4. A client asking in a version we don't speak
/// still gets the full list, alongside the error, so it can retry in one we do.
pub fn respond(request: &Request) -> Vec<u8> {
    let supported = (0..=4).contains(&request.api_version);
    let mut body = Writer::new();
    body.int16(if supported { 0 } else { UNSUPPORTED_VERSION });
    body.compact_array(&SUPPORTED, |w, &(api_key, min_version, max_version)| {
        w.int16(api_key).int16(min_version).int16(max_version).empty_tagged_fields();
    });
    body.int32(0) // throttle_time_ms
        .empty_tagged_fields();
    body.into_bytes()
}
