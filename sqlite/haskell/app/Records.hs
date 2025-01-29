-- | The record format, which is how SQLite stores a row: a header listing each
-- column's "serial type", then the column values back to back.
-- https://www.sqlite.org/fileformat.html#record_format
module Records (TextEncoding (..), decode, decodeText) where

import Cursor
import Data.ByteString (ByteString)
import Data.Int (Int64)
import Data.Text (Text)
import Data.Text.Encoding (decodeUtf16BEWith, decodeUtf16LEWith, decodeUtf8With)
import Data.Text.Encoding.Error (lenientDecode)
import GHC.Float (castWord64ToDouble)
import Values (Value (..))

-- | How text is stored, which the file header says once for the whole database.
data TextEncoding = Utf8 | Utf16le | Utf16be

decodeText :: TextEncoding -> ByteString -> Text
decodeText Utf8 = decodeUtf8With lenientDecode
decodeText Utf16le = decodeUtf16LEWith lenientDecode
decodeText Utf16be = decodeUtf16BEWith lenientDecode

decode :: TextEncoding -> ByteString -> [Value]
decode encoding payload = evalCursor (mapM (readValue encoding) serialTypes) payload headerSize
  where
    -- this count includes the varint itself
    (headerSize, typesStart) = runCursor (fromIntegral <$> varint) payload 0
    serialTypes = evalCursor types payload typesStart
    types = do
      at <- position
      if at >= headerSize then pure [] else (:) <$> varint <*> types

readValue :: TextEncoding -> Int64 -> Cursor Value
readValue encoding serialType = case serialType of
  0 -> pure Null
  1 -> Integer <$> signed 1
  2 -> Integer <$> signed 2
  3 -> Integer <$> signed 3
  4 -> Integer <$> signed 4
  5 -> Integer <$> signed 6
  6 -> Integer <$> signed 8
  7 -> Real . castWord64ToDouble . fromIntegral <$> signed 8
  8 -> pure (Integer 0) -- the constants 0 and 1 take no space in the body at all
  9 -> pure (Integer 1)
  _
    | serialType < 12 -> error ("reserved serial type " ++ show serialType)
    -- From 12 up: even numbers are blobs, odd numbers are text.
    | even serialType -> Blob <$> bytes (fromIntegral ((serialType - 12) `div` 2))
    | otherwise -> Text . decodeText encoding <$> bytes (fromIntegral ((serialType - 13) `div` 2))
