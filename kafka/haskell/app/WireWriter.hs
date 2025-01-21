-- | Writes Kafka's primitive types. The mirror image of "WireReader".
module WireWriter
  ( Builder
  , toStrict
  , int8
  , bool
  , int16
  , int32
  , int64
  , bytes
  , uuid
  , unsignedVarint
  , compactArrayLength
  , compactString
  , compactBytes
  , compactArray
  , compactInt32Array
  , emptyTaggedFields
  ) where

import Data.Bits (shiftR, (.&.), (.|.))
import Data.ByteString (ByteString)
import qualified Data.ByteString as B
import Data.ByteString.Builder (Builder)
import qualified Data.ByteString.Builder as BB
import qualified Data.ByteString.Lazy as BL
import Data.Int (Int16, Int32, Int64, Int8)

toStrict :: Builder -> ByteString
toStrict = BL.toStrict . BB.toLazyByteString

int8 :: Int8 -> Builder
int8 = BB.int8

bool :: Bool -> Builder
bool value = BB.word8 (if value then 1 else 0)

int16 :: Int16 -> Builder
int16 = BB.int16BE

int32 :: Int32 -> Builder
int32 = BB.int32BE

int64 :: Int64 -> Builder
int64 = BB.int64BE

bytes :: ByteString -> Builder
bytes = BB.byteString

uuid :: ByteString -> Builder
uuid = BB.byteString

-- | Seven bits per byte, low bits first. The top bit says another byte follows.
unsignedVarint :: Int -> Builder
unsignedVarint value
  | value < 0x80 = BB.word8 (fromIntegral value)
  | otherwise = BB.word8 (fromIntegral (value .&. 0x7F) .|. 0x80) <> unsignedVarint (value `shiftR` 7)

compactArrayLength :: Int -> Builder
compactArrayLength len = unsignedVarint (len + 1)

-- | COMPACT_RECORDS. Null and empty are different: null is written as 0, empty as 1.
compactBytes :: Maybe ByteString -> Builder
compactBytes Nothing = unsignedVarint 0
compactBytes (Just value) = compactArrayLength (B.length value) <> bytes value

compactString :: Maybe ByteString -> Builder
compactString = compactBytes

compactArray :: (a -> Builder) -> [a] -> Builder
compactArray writeItem items = compactArrayLength (length items) <> foldMap writeItem items

compactInt32Array :: [Int32] -> Builder
compactInt32Array = compactArray int32

-- | An empty set of tagged fields, which ends every flexible-version structure.
emptyTaggedFields :: Builder
emptyTaggedFields = unsignedVarint 0
