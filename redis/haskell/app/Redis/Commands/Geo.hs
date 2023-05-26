{-# LANGUAGE OverloadedStrings #-}

-- | Locations live in an ordinary sorted set. Each score is a 52-bit geohash
-- made by interleaving the bits of the latitude and longitude.
module Redis.Commands.Geo (geoHandlers) where

import Control.Exception (throwIO)
import Control.Monad (forM, when)
import Data.Bits (shiftL, shiftR, (.&.), (.|.))
import Data.ByteString (ByteString)
import qualified Data.ByteString as BS
import Data.Int (Int64)
import Data.List (foldl')
import Data.Maybe (fromMaybe)
import Data.Word (Word64)
import Redis.Commands.SortedSets (zsAdd, zsMembers, zsScore)
import Redis.Database
import Redis.Numbers (formatNumber, parseDouble, showFixed)
import Redis.Resp
import Redis.Types

geoHandlers :: [(ByteString, Handler)]
geoHandlers =
  [ ("GEOADD", geoAdd)
  , ("GEOPOS", geoPos)
  , ("GEODIST", geoDist)
  , ("GEOSEARCH", geoSearch)
  ]

minLatitude, maxLatitude, minLongitude, maxLongitude, latitudeRange, longitudeRange, cells :: Double
minLatitude = -85.05112878
maxLatitude = 85.05112878
minLongitude = -180
maxLongitude = 180
latitudeRange = maxLatitude - minLatitude
longitudeRange = maxLongitude - minLongitude
cells = 67108864 -- 2^26: 26 bits for each coordinate

-- | The exact radius Redis uses, so distances agree with theirs to the millimetre.
earthRadiusMetres :: Double
earthRadiusMetres = 6372797.560856

parseCoordinate :: ByteString -> IO Double
parseCoordinate text = maybe (cmdError "ERR value is not a valid float") pure (parseDouble text)

metresPer :: ByteString -> IO Double
metresPer unit = case lowerB unit of
  "m" -> pure 1
  "km" -> pure 1000
  "mi" -> pure 1609.34
  "ft" -> pure 0.3048
  _ -> cmdError "ERR unsupported unit provided. please use M, KM, FT, MI"

geoAdd :: Handler
geoAdd env _ args = do
  key <- argAt args 1
  let triples = drop 2 args
  when (null triples || length triples `mod` 3 /= 0) $ throwIO WrongArgs
  scored <- forM (threes triples) $ \(lonText, latText, member) -> do
    longitude <- parseCoordinate lonText
    latitude <- parseCoordinate latText
    when (longitude < minLongitude || longitude > maxLongitude || latitude < minLatitude || latitude > maxLatitude) $
      cmdError (BS.concat ["ERR invalid longitude,latitude pair ", showFixed 6 longitude, ",", showFixed 6 latitude])
    pure (member, fromIntegral (encode longitude latitude) :: Double)
  existing <- getZSet env key
  let step (added, z) (m, v) = let (new, z') = zsAdd m v z in (if new then added + 1 else added, z')
      (count, result) = foldl' step (0 :: Int, fromMaybe emptyZSet existing) scored
  dbPut env key (VZSet result)
  pure (integer count)
  where
    threes (a : b : c : rest) = (a, b, c) : threes rest
    threes _ = []

geoPos :: Handler
geoPos env _ args = do
  existing <- getZSet env =<< argAt args 1
  pure $
    array
      [ case existing >>= zsScore member of
          Nothing -> nullArray
          Just score ->
            let (longitude, latitude) = decode (scoreBits score)
             in bulkArray [formatNumber longitude, formatNumber latitude]
      | member <- drop 2 args
      ]

geoDist :: Handler
geoDist env _ args = do
  existing <- getZSet env =<< argAt args 1
  unit <- if length args > 4 then metresPer (args !! 4) else pure 1
  case existing of
    Nothing -> pure nullBulk
    Just z -> do
      first <- argAt args 2
      second <- argAt args 3
      pure $ case (zsScore first z, zsScore second z) of
        (Just a, Just b) ->
          bulk (showFixed 4 (haversine (decode (scoreBits a)) (decode (scoreBits b)) / unit))
        _ -> nullBulk

-- | Only the FROMLONLAT ... BYRADIUS ... form, which is all the challenge asks for.
geoSearch :: Handler
geoSearch env _ args = do
  let n = length args
      go i centre radius
        | i >= n = pure (centre, radius)
        | otherwise = case upperB (args !! i) of
            "FROMLONLAT" -> do
              lon <- parseCoordinate =<< argAt args (i + 1)
              lat <- parseCoordinate =<< argAt args (i + 2)
              go (i + 3) (Just (lon, lat)) radius
            "BYRADIUS" -> do
              r <- parseCoordinate =<< argAt args (i + 1)
              u <- metresPer =<< argAt args (i + 2)
              go (i + 3) centre (Just (r * u))
            _ -> go (i + 1) centre radius -- ASC, DESC and friends don't change which members match
  found <- go 2 Nothing Nothing
  case found of
    (Just centre, Just radiusMetres) -> do
      existing <- getZSet env =<< argAt args 1
      pure $
        bulkArray
          [ member
          | Just z <- [existing]
          , (member, score) <- zsMembers z
          , haversine centre (decode (scoreBits score)) <= radiusMetres
          ]
    _ -> cmdError "ERR syntax error"

-- | Scores are whole numbers held in a double, like Java's longValue().
scoreBits :: Double -> Word64
scoreBits score = fromIntegral (truncate score :: Int64)

encode :: Double -> Double -> Word64
encode longitude latitude =
  spreadBits (cell (latitude - minLatitude) latitudeRange)
    .|. (spreadBits (cell (longitude - minLongitude) longitudeRange) `shiftL` 1)

-- | {longitude, latitude}: the middle of the cell the score points to.
decode :: Word64 -> (Double, Double)
decode score =
  let latitudeCell = fromIntegral (gatherBits score) :: Double
      longitudeCell = fromIntegral (gatherBits (score `shiftR` 1)) :: Double
      latitude = minLatitude + latitudeRange * (latitudeCell + 0.5) / cells
      longitude = minLongitude + longitudeRange * (longitudeCell + 0.5) / cells
   in (longitude, latitude)

cell :: Double -> Double -> Word64
cell offset range = fromIntegral (min (truncate (cells * offset / range) :: Int64) (67108864 - 1))

-- | Moves bit n of a 32-bit value to bit 2n, leaving gaps for the other coordinate.
spreadBits :: Word64 -> Word64
spreadBits v0 =
  let v1 = v0 .&. 0xFFFFFFFF
      v2 = (v1 .|. (v1 `shiftL` 16)) .&. 0x0000FFFF0000FFFF
      v3 = (v2 .|. (v2 `shiftL` 8)) .&. 0x00FF00FF00FF00FF
      v4 = (v3 .|. (v3 `shiftL` 4)) .&. 0x0F0F0F0F0F0F0F0F
      v5 = (v4 .|. (v4 `shiftL` 2)) .&. 0x3333333333333333
   in (v5 .|. (v5 `shiftL` 1)) .&. 0x5555555555555555

-- | The reverse of spreadBits: picks out the even bits and packs them together.
gatherBits :: Word64 -> Word64
gatherBits v0 =
  let v1 = v0 .&. 0x5555555555555555
      v2 = (v1 .|. (v1 `shiftR` 1)) .&. 0x3333333333333333
      v3 = (v2 .|. (v2 `shiftR` 2)) .&. 0x0F0F0F0F0F0F0F0F
      v4 = (v3 .|. (v3 `shiftR` 4)) .&. 0x00FF00FF00FF00FF
      v5 = (v4 .|. (v4 `shiftR` 8)) .&. 0x0000FFFF0000FFFF
   in (v5 .|. (v5 `shiftR` 16)) .&. 0x00000000FFFFFFFF

toRadians :: Double -> Double
toRadians degrees = degrees * (pi / 180)

-- | Great-circle distance between two (longitude, latitude) points, in metres.
haversine :: (Double, Double) -> (Double, Double) -> Double
haversine (fromLon, fromLat) (toLon, toLat) =
  let lat1 = toRadians fromLat
      lat2 = toRadians toLat
      u = sin ((lat2 - lat1) / 2)
      v = sin (toRadians (toLon - fromLon) / 2)
   in 2 * earthRadiusMetres * asin (sqrt (u * u + cos lat1 * cos lat2 * v * v))
