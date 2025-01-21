-- | ApiVersions (key 18): tells clients which APIs we support and in which versions.
module ApiVersions (respond) where

import Data.Int (Int16)

import Request
import qualified WireWriter as W

unsupportedVersion :: Int16
unsupportedVersion = 35

-- | (api key, min version, max version)
supported :: [(Int16, Int16, Int16)]
supported =
  [ (apiProduce, 0, 11)
  , (apiFetch, 0, 16)
  , (apiVersions, 0, 4)
  , (apiDescribeTopicPartitions, 0, 0)
  ]

-- | Response body, version 4. A client asking in a version we don't speak
-- still gets the full list, alongside the error, so it can retry in one we do.
respond :: Request -> W.Builder
respond request =
  W.int16 (if versionSupported then 0 else unsupportedVersion)
    <> W.compactArray writeApi supported
    <> W.int32 0 -- throttle_time_ms
    <> W.emptyTaggedFields
  where
    versionSupported = apiVersion request >= 0 && apiVersion request <= 4
    writeApi (key, minVersion, maxVersion) =
      W.int16 key <> W.int16 minVersion <> W.int16 maxVersion <> W.emptyTaggedFields
