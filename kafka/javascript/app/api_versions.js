// ApiVersions (key 18): tells clients which APIs we support and in which versions.
import { WireWriter } from "./wire.js";
import { ApiKey } from "./api_keys.js";

const UNSUPPORTED_VERSION = 35;

const SUPPORTED = [
  { apiKey: ApiKey.PRODUCE, minVersion: 0, maxVersion: 11 },
  { apiKey: ApiKey.FETCH, minVersion: 0, maxVersion: 16 },
  { apiKey: ApiKey.API_VERSIONS, minVersion: 0, maxVersion: 4 },
  { apiKey: ApiKey.DESCRIBE_TOPIC_PARTITIONS, minVersion: 0, maxVersion: 0 },
];

/**
 * Response body, version 4. A client asking in a version we don't speak
 * still gets the full list, alongside the error, so it can retry in one we do.
 */
export function respond(request) {
  const supported = request.apiVersion >= 0 && request.apiVersion <= 4;
  const body = new WireWriter().int16(supported ? 0 : UNSUPPORTED_VERSION);
  body.compactArray(SUPPORTED, (api) =>
    body.int16(api.apiKey).int16(api.minVersion).int16(api.maxVersion).emptyTaggedFields(),
  );
  return body
    .int32(0) // throttle_time_ms
    .emptyTaggedFields()
    .toBuffer();
}
