{-# LANGUAGE OverloadedStrings #-}

-- | Bitmaps aren't a type of their own: they're strings read and written one
-- bit at a time, and bit 0 is the highest bit of the first byte.
module Redis.Commands.Bitmaps (bitmapHandlers) where

import Control.Exception (throwIO)
import Control.Monad (when)
import Data.Bits (complement, popCount, shiftR, testBit, xor, (.&.), (.|.))
import Data.ByteString (ByteString)
import qualified Data.ByteString as BS
import Data.Int (Int64)
import Data.List (foldl')
import Data.Maybe (fromMaybe)
import Data.Word (Word8)
import Redis.Database
import Redis.Numbers (longArg, parseLong)
import Redis.Resp
import Redis.Types

bitmapHandlers :: [(ByteString, Handler)]
bitmapHandlers =
  [ ("SETBIT", setBit')
  , ("GETBIT", getBit')
  , ("STRLEN", \env _ args -> integer . BS.length <$> (bytesOf env =<< argAt args 1))
  , ("BITCOUNT", bitCount)
  , ("BITOP", bitOp)
  ]

-- | Real Redis stops at 512MB strings, which is 2^32 bits.
maxOffset :: Int64
maxOffset = 4294967295

parseOffset :: ByteString -> IO Int64
parseOffset text = case parseLong text of
  Just n | n >= 0 && n <= maxOffset -> pure n
  _ -> cmdError "ERR bit offset is not an integer or out of range"

bytesOf :: Env -> ByteString -> IO ByteString
bytesOf env key = fromMaybe BS.empty <$> getString env key

maskFor :: Int64 -> Word8
maskFor offset = 0x80 `shiftR` fromIntegral (offset .&. 7)

setBit' :: Handler
setBit' env _ args = do
  key <- argAt args 1
  offset <- parseOffset =<< argAt args 2
  bit <- argAt args 3
  when (bit /= "0" && bit /= "1") $ cmdError "ERR bit is not an integer or out of range"
  old <- bytesOf env key
  let index = fromIntegral (offset `shiftR` 3) :: Int
      bytes =
        if index >= BS.length old
          then old <> BS.replicate (index + 1 - BS.length old) 0 -- new bytes come in as zeros
          else old
      mask = maskFor offset
      current = BS.index bytes index
      previous = if current .&. mask /= 0 then 1 else 0 :: Int
      updated = if bit == "1" then current .|. mask else current .&. complement mask
  dbPut env key (VString (BS.concat [BS.take index bytes, BS.singleton updated, BS.drop (index + 1) bytes]))
  pure (integer previous)

getBit' :: Handler
getBit' env _ args = do
  bytes <- bytesOf env =<< argAt args 1
  offset <- parseOffset =<< argAt args 2
  let index = offset `shiftR` 3
  pure $
    if index >= fromIntegral (BS.length bytes)
      then integer (0 :: Int)
      else integer (if BS.index bytes (fromIntegral index) .&. maskFor offset /= 0 then 1 else 0 :: Int)

bitCount :: Handler
bitCount env _ args = do
  bytes <- bytesOf env =<< argAt args 1
  let len = BS.length bytes
  (start, end) <-
    if length args >= 4
      then do
        -- Byte positions, inclusive, and negative ones count back from the end.
        s <- longArg =<< argAt args 2
        e <- longArg =<< argAt args 3
        pure (clamp s len, min (clamp e len) (len - 1))
      else pure (0, len - 1)
  let selected = if start > end then BS.empty else BS.take (end - start + 1) (BS.drop start bytes)
  pure (integer (BS.foldl' (\n w -> n + popCount w) 0 selected))

clamp :: Int64 -> Int -> Int
clamp index len =
  let i = if index < 0 then index + fromIntegral len else index
   in fromIntegral (max 0 (min i (fromIntegral (maxBound :: Int))))

bitOp :: Handler
bitOp env _ args = do
  operation <- upperB <$> argAt args 1
  destination <- argAt args 2
  let sources = drop 3 args
  when (null sources) $ throwIO WrongArgs
  when (operation == "NOT" && length sources /= 1) $
    cmdError "ERR BITOP NOT must be called with a single source key."
  inputs <- mapM (bytesOf env) sources
  let len = maximum (0 : map BS.length inputs)
      pad b = b <> BS.replicate (len - BS.length b) 0 -- shorter inputs act zero-padded
      known = operation `elem` ["AND", "OR", "XOR"]
  when (len > 0 && length inputs >= 2 && not known) $ cmdError "ERR syntax error"
  let combine = case operation of
        "AND" -> (.&.)
        "OR" -> (.|.)
        _ -> xor
      padded = map pad inputs
      combined = case padded of
        (first : rest) -> foldl' (BS.packZipWith combine) first rest
        [] -> BS.empty
      result = if operation == "NOT" then BS.map complement combined else combined
  if len == 0
    then () <$ dbRemove env destination
    else do
      dbPut env destination (VString result)
      dbExpireAt env destination Nothing
  pure (integer len)
