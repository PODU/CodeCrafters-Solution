{-# LANGUAGE OverloadedStrings #-}

-- | Writing replies in the Redis wire format, and reading commands off a
-- connection (or a file) however the bytes happen to be split up.
module Redis.Resp
  ( simple
  , errorR
  , integer
  , bulk
  , array
  , bulkArray
  , ok
  , nullBulk
  , nullArray
  , emptyArray
  , isError
  , Reader
  , ProtocolError (..)
  , newReader
  , readerFromBytes
  , bytesRead
  , readCommand
  , readLine
  , readSnapshot
  ) where

import Control.Exception (Exception, throwIO)
import Control.Monad (replicateM, unless, when)
import Data.ByteString (ByteString)
import qualified Data.ByteString as BS
import qualified Data.ByteString.Char8 as BC
import Data.IORef
import Data.Int (Int64)
import Data.Word (Word8)

simple :: ByteString -> ByteString
simple t = BS.concat ["+", t, "\r\n"]

errorR :: ByteString -> ByteString
errorR m = BS.concat ["-", m, "\r\n"]

integer :: Integral a => a -> ByteString
integer n = BS.concat [":", BC.pack (show (toInteger n)), "\r\n"]

bulk :: ByteString -> ByteString
bulk t = BS.concat ["$", BC.pack (show (BS.length t)), "\r\n", t, "\r\n"]

array :: [ByteString] -> ByteString
array items = BS.concat (BS.concat ["*", BC.pack (show (length items)), "\r\n"] : items)

-- | An array of bulk strings, which is also exactly how a command looks on the wire.
bulkArray :: [ByteString] -> ByteString
bulkArray = array . map bulk

ok, nullBulk, nullArray, emptyArray :: ByteString
ok = "+OK\r\n"
nullBulk = "$-1\r\n"
nullArray = "*-1\r\n"
emptyArray = "*0\r\n"

isError :: ByteString -> Bool
isError r = not (BS.null r) && BS.head r == 45

data ProtocolError = ProtocolError String
  deriving (Show)

instance Exception ProtocolError

-- | A buffered reader that also counts every byte it hands out, which is what
-- a replica's offset is made of.
data Reader = Reader
  { rRecv :: IO ByteString
  , rBuf :: IORef ByteString
  , rCount :: IORef Int64
  }

-- | The action returns more bytes, or an empty string once the other side is gone.
newReader :: IO ByteString -> IO Reader
newReader recvFn = Reader recvFn <$> newIORef BS.empty <*> newIORef 0

-- | A reader over bytes we already have, like a whole AOF file.
readerFromBytes :: ByteString -> IO Reader
readerFromBytes bytes = do
  rest <- newIORef bytes
  newReader (atomicModifyIORef' rest (\b -> (BS.empty, b)))

bytesRead :: Reader -> IO Int64
bytesRead = readIORef . rCount

consume :: Reader -> Int -> IO ()
consume r n = modifyIORef' (rCount r) (+ fromIntegral n)

readByteMaybe :: Reader -> IO (Maybe Word8)
readByteMaybe r = do
  buf <- readIORef (rBuf r)
  if not (BS.null buf)
    then take1 buf
    else do
      chunk <- rRecv r
      if BS.null chunk then pure Nothing else take1 chunk
  where
    take1 b = do
      writeIORef (rBuf r) (BS.tail b)
      consume r 1
      pure (Just (BS.head b))

-- | One line, without its line ending.
readLine :: Reader -> IO ByteString
readLine r = go []
  where
    go acc = do
      buf <- readIORef (rBuf r)
      case BS.elemIndex 10 buf of
        Just i -> do
          let (line, rest) = BS.splitAt i buf
          writeIORef (rBuf r) (BS.drop 1 rest)
          consume r (i + 1)
          let full = BS.concat (reverse (line : acc))
          pure $
            if not (BS.null full) && BS.last full == 13
              then BS.init full
              else full
        Nothing -> do
          writeIORef (rBuf r) BS.empty
          consume r (BS.length buf)
          chunk <- rRecv r
          when (BS.null chunk) $ throwIO (ProtocolError "connection closed mid-line")
          writeIORef (rBuf r) chunk
          go (buf : acc)

readExactly :: Reader -> Int -> IO ByteString
readExactly r n
  | n < 0 = throwIO (ProtocolError "negative length")
  | otherwise = go n []
  where
    go need acc = do
      buf <- readIORef (rBuf r)
      if BS.length buf >= need
        then do
          let (a, b) = BS.splitAt need buf
          writeIORef (rBuf r) b
          consume r need
          pure (BS.copy (BS.concat (reverse (a : acc))))
        else do
          writeIORef (rBuf r) BS.empty
          consume r (BS.length buf)
          chunk <- rRecv r
          when (BS.null chunk) $ throwIO (ProtocolError "connection closed mid-value")
          writeIORef (rBuf r) chunk
          go (need - BS.length buf) (buf : acc)

expect :: Reader -> Word8 -> IO ()
expect r c = do
  b <- readByteMaybe r
  unless (b == Just c) $ throwIO (ProtocolError ("expected " ++ show c ++ " but got " ++ show b))

lineInt :: Reader -> IO Int
lineInt r = do
  line <- readLine r
  case BC.readInt line of
    Just (n, rest) | BS.null rest -> pure n
    _ -> throwIO (ProtocolError "bad length")

-- | The next command as its arguments, or Nothing once the other side hangs up.
-- A line that doesn't start with '*' is an inline command, as typed into telnet.
readCommand :: Reader -> IO (Maybe [ByteString])
readCommand r = do
  first <- readByteMaybe r
  case first of
    Nothing -> pure Nothing
    Just 42 -> do
      count <- lineInt r
      args <- replicateM count $ do
        expect r 36
        len <- lineInt r
        value <- readExactly r len
        _ <- readExactly r 2
        pure value
      pure (Just args)
    Just b -> do
      line <- readLine r
      pure (Just (map BS.copy (filter (not . BS.null) (BS.splitWith isSpace (BS.cons b line)))))
  where
    isSpace w = w == 32 || (w >= 9 && w <= 13)

-- | The snapshot a master sends after FULLRESYNC: a bulk string without the trailing CRLF.
readSnapshot :: Reader -> IO ByteString
readSnapshot r = do
  expect r 36
  len <- lineInt r
  readExactly r len
