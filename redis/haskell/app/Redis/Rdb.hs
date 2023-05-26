-- | Reads RDB snapshots. Only string values are supported, which covers the
-- challenge. Layout: https://rdb.fnordig.de/file_format.html
module Redis.Rdb
  ( loadRdb
  , loadRdbFile
  , parseRdb
  ) where

import Control.Exception (IOException, try)
import Control.Monad (forM_, when)
import Data.Bits (Bits, shiftL, shiftR, (.&.), (.|.))
import Data.ByteString (ByteString)
import qualified Data.ByteString as BS
import qualified Data.ByteString.Char8 as BC
import Data.Int (Int16, Int32, Int64, Int8)
import Data.Word (Word16, Word32, Word64)
import Redis.Database (dbExpireAt, dbPut, nowMillis)
import Redis.Types

-- | A missing (or unreadable) file just means we start out empty.
-- The caller holds the lock.
loadRdbFile :: Env -> FilePath -> IO ()
loadRdbFile env path = do
  r <- try (BS.readFile path) :: IO (Either IOException ByteString)
  either (const (pure ())) (loadRdb env) r

-- | Loads every live key. The caller holds the lock.
loadRdb :: Env -> ByteString -> IO ()
loadRdb env bytes =
  forM_ (parseRdb bytes) $ \(key, value, expiresAt) -> do
    now <- nowMillis
    when (maybe True (> now) expiresAt) $ do
      dbPut env key (VString value)
      dbExpireAt env key expiresAt

-- | The string entries, in file order. Parsing stops quietly at anything we
-- can't read, keeping what came before it.
parseRdb :: ByteString -> [(ByteString, ByteString, Maybe Int64)]
parseRdb bs
  | BS.length bs < 9 || not (BC.pack "REDIS" `BS.isPrefixOf` bs) = []
  | otherwise = go (BS.drop 9 bs) Nothing
  where
    go b expiry = case BS.uncons b of
      Nothing -> []
      Just (op, rest) -> case op of
        0xFA -> case readString rest >>= (readString . snd) of -- metadata name, value
          Just (_, r) -> go r expiry
          Nothing -> []
        0xFE -> case readLength rest of -- select db
          Just (_, r) -> go r expiry
          Nothing -> []
        0xFB -> case readLength rest >>= (readLength . snd) of -- hash table sizes
          Just (_, r) -> go r expiry
          Nothing -> []
        0xFD -> case takeN 4 rest of -- expiry in seconds, 4 bytes little endian
          Just (w, r) -> go r (Just (fromIntegral (le w :: Word32) * 1000))
          Nothing -> []
        0xFC -> case takeN 8 rest of -- expiry in milliseconds, 8 bytes little endian
          Just (w, r) -> go r (Just (fromIntegral (le w :: Word64)))
          Nothing -> []
        0xFF -> [] -- a checksum follows, which we don't check
        0x00 -> case readString rest of
          Just (key, r1) -> case readString r1 of
            Just (value, r2) -> (key, value, expiry) : go r2 Nothing
            Nothing -> []
          Nothing -> []
        _ -> []

takeN :: Int -> ByteString -> Maybe (ByteString, ByteString)
takeN n b
  | n >= 0 && BS.length b >= n = Just (BS.splitAt n b)
  | otherwise = Nothing

-- | Little-endian unsigned value of the given bytes.
le :: (Num a, Bits a) => ByteString -> a
le = BS.foldr (\x acc -> (acc `shiftL` 8) .|. fromIntegral x) 0

-- | Big-endian unsigned value of the given bytes.
be :: (Num a, Bits a) => ByteString -> a
be = BS.foldl' (\acc x -> (acc `shiftL` 8) .|. fromIntegral x) 0

-- | The top two bits of the first byte say how the length is stored: 6 bits,
-- 14 bits, or 4 more bytes. 0b11 is a special string encoding instead.
readLength :: ByteString -> Maybe (Int, ByteString)
readLength b = do
  (first, r) <- BS.uncons b
  case first `shiftR` 6 of
    0 -> Just (fromIntegral (first .&. 0x3F), r)
    1 -> do
      (second, r2) <- BS.uncons r
      Just ((fromIntegral (first .&. 0x3F) `shiftL` 8) .|. fromIntegral second, r2)
    2 -> do
      (w, r2) <- takeN 4 r
      Just (fromIntegral (fromIntegral (be w :: Word32) :: Int32), r2)
    _ -> Nothing

-- | A length-prefixed string, or a small integer stored as little-endian bytes.
readString :: ByteString -> Maybe (ByteString, ByteString)
readString b = do
  (first, rest) <- BS.uncons b
  if first `shiftR` 6 == 3
    then case first .&. 0x3F of
      0 -> do
        (w, r) <- takeN 1 rest
        Just (BC.pack (show (fromIntegral (BS.head w) :: Int8)), r)
      1 -> do
        (w, r) <- takeN 2 rest
        Just (BC.pack (show (fromIntegral (le w :: Word16) :: Int16)), r)
      2 -> do
        (w, r) <- takeN 4 rest
        Just (BC.pack (show (fromIntegral (le w :: Word32) :: Int32)), r)
      _ -> Nothing -- LZF-compressed strings aren't supported
    else do
      (n, r) <- readLength b
      (s, r2) <- takeN n r
      Just (BS.copy s, r2)
