-- | Reads Kafka's primitive types. Everything is big-endian. "Compact" types
-- belong to the newer flexible versions: their lengths are unsigned varints
-- holding length + 1, so 0 can mean null.
module WireReader
  ( Reader
  , runReader
  , evalReader
  , bytes
  , remaining
  , int8
  , int16
  , int32
  , int64
  , uuid
  , unsignedVarint
  , varint
  , varlong
  , nullableString
  , compactString
  , compactBytes
  , compactArray
  , int32Array
  , skipTaggedFields
  , beInt32At
  , beInt64At
  ) where

import Control.Monad (replicateM, replicateM_)
import Data.Bits (shiftL, shiftR, testBit, xor, (.&.), (.|.))
import Data.ByteString (ByteString)
import qualified Data.ByteString as B
import Data.Int (Int16, Int32, Int64, Int8)
import Data.Word (Word64)

-- | A parser over a strict ByteString that fails cleanly on truncated input.
newtype Reader a = Reader {runReader :: ByteString -> Either String (a, ByteString)}

instance Functor Reader where
  fmap f (Reader r) = Reader $ \input -> do
    (a, rest) <- r input
    pure (f a, rest)

instance Applicative Reader where
  pure a = Reader $ \input -> Right (a, input)
  Reader rf <*> Reader ra = Reader $ \input -> do
    (f, rest) <- rf input
    (a, rest') <- ra rest
    pure (f a, rest')

instance Monad Reader where
  Reader r >>= k = Reader $ \input -> do
    (a, rest) <- r input
    runReader (k a) rest

instance MonadFail Reader where
  fail message = Reader $ \_ -> Left message

evalReader :: Reader a -> ByteString -> Either String a
evalReader reader input = fst <$> runReader reader input

bytes :: Int -> Reader ByteString
bytes count = Reader $ \input ->
  if count < 0 || B.length input < count
    then Left ("wanted " ++ show count ++ " bytes, only " ++ show (B.length input) ++ " left")
    else Right (B.splitAt count input)

-- | Everything that's left.
remaining :: Reader ByteString
remaining = Reader $ \input -> Right (input, B.empty)

bigEndian :: ByteString -> Word64
bigEndian = B.foldl' (\acc byte -> (acc `shiftL` 8) .|. fromIntegral byte) 0

-- fromIntegral from Word64 wraps, which turns the unsigned bits into the signed value.
int8 :: Reader Int8
int8 = fromIntegral . bigEndian <$> bytes 1

int16 :: Reader Int16
int16 = fromIntegral . bigEndian <$> bytes 2

int32 :: Reader Int32
int32 = fromIntegral . bigEndian <$> bytes 4

int64 :: Reader Int64
int64 = fromIntegral . bigEndian <$> bytes 8

uuid :: Reader ByteString
uuid = bytes 16

-- | For fixed-position fields in record batches whose length has already been checked.
beInt32At :: Int -> ByteString -> Int32
beInt32At position = fromIntegral . bigEndian . B.take 4 . B.drop position

beInt64At :: Int -> ByteString -> Int64
beInt64At position = fromIntegral . bigEndian . B.take 8 . B.drop position

-- | Seven bits per byte, low bits first. The top bit says another byte follows.
unsignedVarlong :: Reader Word64
unsignedVarlong = go 0 0
  where
    go :: Int -> Word64 -> Reader Word64
    go shift acc
      | shift > 63 = fail "varint is too long"
      | otherwise = do
          byte <- bigEndian <$> bytes 1
          let acc' = acc .|. ((byte .&. 0x7F) `shiftL` shift)
          if testBit byte 7 then go (shift + 7) acc' else pure acc'

unsignedVarint :: Reader Int
unsignedVarint = fromIntegral <$> unsignedVarlong

-- | Signed varints are zigzag encoded, so small negative numbers stay small: 0, -1, 1, -2...
varlong :: Reader Int64
varlong = do
  raw <- unsignedVarlong
  pure (fromIntegral (raw `shiftR` 1) `xor` negate (fromIntegral (raw .&. 1)))

varint :: Reader Int
varint = fromIntegral <$> varlong

-- | The old-style string: an int16 length, -1 for null.
nullableString :: Reader (Maybe ByteString)
nullableString = do
  len <- int16
  if len < 0 then pure Nothing else Just <$> bytes (fromIntegral len)

-- | COMPACT_BYTES / COMPACT_RECORDS: raw bytes, possibly null.
compactBytes :: Reader (Maybe ByteString)
compactBytes = do
  lenPlusOne <- unsignedVarint
  if lenPlusOne == 0 then pure Nothing else Just <$> bytes (lenPlusOne - 1)

compactString :: Reader (Maybe ByteString)
compactString = compactBytes

-- | A compact array of items. A null array counts as empty.
compactArray :: Reader a -> Reader [a]
compactArray item = do
  lenPlusOne <- unsignedVarint
  replicateM (max 0 (lenPlusOne - 1)) item

int32Array :: Reader [Int32]
int32Array = compactArray int32

-- | Tagged fields are optional extras. We don't use any, so we just step over them.
skipTaggedFields :: Reader ()
skipTaggedFields = do
  count <- unsignedVarint
  replicateM_ count $ do
    _tag <- unsignedVarint
    size <- unsignedVarint
    _ <- bytes size
    pure ()
