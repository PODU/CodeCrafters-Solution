-- | Reads big-endian numbers and SQLite varints out of a byte string, moving forward as it goes.
module Cursor
  ( Cursor
  , runCursor
  , evalCursor
  , position
  , u8
  , u16
  , u32
  , signed
  , varint
  , bytes
  ) where

import Control.Monad (ap, liftM)
import Data.Bits (shiftL, (.&.), (.|.))
import Data.ByteString (ByteString)
import qualified Data.ByteString as BS
import Data.Int (Int64, Int8)

-- | Reads from the whole byte string, starting at a position, and gives back the position it stopped at.
newtype Cursor a = Cursor {runCursor :: ByteString -> Int -> (a, Int)}

instance Functor Cursor where
  fmap = liftM

instance Applicative Cursor where
  pure x = Cursor $ \_ at -> (x, at)
  (<*>) = ap

instance Monad Cursor where
  Cursor m >>= k = Cursor $ \input at -> case m input at of
    (x, next) -> next `seq` runCursor (k x) input next

evalCursor :: Cursor a -> ByteString -> Int -> a
evalCursor cursor input at = fst (runCursor cursor input at)

position :: Cursor Int
position = Cursor $ \_ at -> (at, at)

u8 :: Cursor Int
u8 = Cursor $ \input at -> (fromIntegral (BS.index input at), at + 1)

u16 :: Cursor Int
u16 = do
  high <- u8
  low <- u8
  pure (high `shiftL` 8 .|. low)

u32 :: Cursor Int
u32 = do
  high <- u16
  low <- u16
  pure (high `shiftL` 16 .|. low)

-- | A signed big-endian integer of 1 to 8 bytes, as used in records.
signed :: Int -> Cursor Int64
signed count = do
  first <- u8
  -- the first byte keeps its sign
  go (count - 1) (fromIntegral (fromIntegral first :: Int8))
  where
    go 0 value = pure value
    go left value = do
      b <- u8
      go (left - 1) (value `shiftL` 8 .|. fromIntegral b)

-- | A varint is 1 to 9 bytes. Each of the first eight bytes gives 7 bits and
-- uses its high bit to say "more follows". A ninth byte, if there is one,
-- gives all 8 of its bits.
varint :: Cursor Int64
varint = go (0 :: Int) 0
  where
    go 8 value = do
      b <- u8
      pure (value `shiftL` 8 .|. fromIntegral b)
    go i value = do
      b <- u8
      let next = value `shiftL` 7 .|. fromIntegral (b .&. 0x7F)
      if b .&. 0x80 == 0 then pure next else go (i + 1) next

bytes :: Int -> Cursor ByteString
bytes count = Cursor $ \input at -> (BS.take count (BS.drop at input), at + count)
