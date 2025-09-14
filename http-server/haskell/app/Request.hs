-- | One parsed HTTP/1.x request, and the code that reads requests off a connection.
module Request
  ( Request (..)
  , BadRequest (..)
  , IdleTimeout (..)
  , Input
  , newInput
  , readRequest
  , header
  , path
  , keepAlive
  , lower
  , strip
  , splitOn
  ) where

import Control.Exception (Exception, throwIO)
import Data.ByteString (ByteString)
import qualified Data.ByteString as BS
import qualified Data.ByteString.Char8 as BC
import Data.Char (digitToInt, isHexDigit, toLower)
import Data.IORef (IORef, newIORef, readIORef, writeIORef)
import Data.List (dropWhileEnd, isInfixOf)
import Network.Socket (Socket)
import Network.Socket.ByteString (recv)
import System.Timeout (timeout)

-- | Header names are stored in lower case, since they're case-insensitive.
data Request = Request
  { reqMethod :: String
  , reqTarget :: String
  , reqVersion :: String
  , reqHeaders :: [(String, String)]
  , reqBody :: ByteString
  }

-- | The request was malformed. The status is the error to answer with, usually 400.
data BadRequest = BadRequest Int String
  deriving (Show)

instance Exception BadRequest

-- | Nothing arrived on the connection for the idle timeout.
data IdleTimeout = IdleTimeout
  deriving (Show)

instance Exception IdleTimeout

maxLine, maxHeaders, maxBody :: Int
maxLine = 8 * 1024
maxHeaders = 100
maxBody = 16 * 1024 * 1024

header :: String -> Request -> Maybe String
header name = lookup (lower name) . reqHeaders

-- | The path part of the target, without any "?query".
path :: Request -> String
path = takeWhile (/= '?') . reqTarget

-- | Should the connection stay open after this request? HTTP/1.1 keeps it
-- open unless told "close", and HTTP/1.0 closes it unless told "keep-alive".
keepAlive :: Request -> Bool
keepAlive request
  | reqVersion request == "HTTP/1.0" = "keep-alive" `isInfixOf` tokens
  | otherwise = not ("close" `isInfixOf` tokens)
  where
    tokens = maybe "" lower (header "Connection" request)

-- | A connection being read from. Bytes that arrive past the end of one
-- request stay in the buffer for the next.
data Input = Input
  { inSocket :: Socket
  , inTimeout :: Int
  , inBuffer :: IORef ByteString
  }

-- | Reads from the socket, giving up with 'IdleTimeout' when a read waits longer than the timeout (in microseconds).
newInput :: Int -> Socket -> IO Input
newInput micros sock = Input sock micros <$> newIORef BS.empty

-- | Reads the next request, or returns Nothing if the client closed the connection cleanly between requests.
-- Throws 'BadRequest' for a malformed one.
readRequest :: Input -> IO (Maybe Request)
readRequest input = skipBlankLines >>= traverse (parseRequest input)
  where
    -- Some clients send stray blank lines between requests, and RFC 9112 says to skip them.
    skipBlankLines = do
      line <- readLine input
      case line of
        Just "" -> skipBlankLines
        _ -> pure line

parseRequest :: Input -> String -> IO Request
parseRequest input requestLine = case splitOn ' ' requestLine of
  [method, target, version]
    | null method || null target -> badLine
    | version /= "HTTP/1.1" && version /= "HTTP/1.0" ->
        throwIO (BadRequest 505 ("unsupported version " ++ version))
    | otherwise -> do
        headers <- readHeaders input
        body <- readBody input headers
        pure (Request method target version headers body)
  _ -> badLine
  where
    badLine = throwIO (BadRequest 400 ("bad request line: " ++ requestLine))

readHeaders :: Input -> IO [(String, String)]
readHeaders input = go []
  where
    go headers = do
      line <- readLine input >>= orFail 400 "connection closed in the middle of the headers"
      case line of
        "" -> pure headers -- a blank line ends the headers
        _
          | length headers >= maxHeaders -> throwIO (BadRequest 431 "too many headers")
          | (name@(_ : _), _ : value) <- break (== ':') line ->
              go (merge (lower (strip name)) (strip value) headers)
          | otherwise -> throwIO (BadRequest 400 ("bad header line: " ++ line))

    -- A repeated header is the same as one header with the values joined by commas.
    merge name value [] = [(name, value)]
    merge name value ((existing, first) : rest)
      | existing == name = (existing, first ++ ", " ++ value) : rest
      | otherwise = (existing, first) : merge name value rest

readBody :: Input -> [(String, String)] -> IO ByteString
readBody input headers = case (lookup "transfer-encoding" headers, lookup "content-length" headers) of
  (Just encoding, _)
    | lower encoding == "chunked" -> readChunked input
    | otherwise -> throwIO (BadRequest 501 ("unsupported transfer encoding " ++ encoding))
  (Nothing, Nothing) -> pure BS.empty
  (Nothing, Just contentLength) -> case parseInteger 10 64 contentLength of
    Just len
      | len > toInteger maxBody -> throwIO (BadRequest 413 "body too big")
      | len >= 0 ->
          readBytes input (fromInteger len)
            >>= orFail 400 "connection closed before the whole body arrived"
    _ -> throwIO (BadRequest 400 ("bad Content-Length: " ++ contentLength))

-- | Chunked bodies are a series of "<size in hex>\r\n<data>\r\n", ending with a chunk of size 0.
readChunked :: Input -> IO ByteString
readChunked input = go 0 []
  where
    go total chunks = do
      sizeLine <- readLine input >>= orFail 400 "connection closed in the middle of a chunked body"
      let hex = strip (takeWhile (/= ';') sizeLine) -- chunk extensions can follow the size; they're ignored
      size <- orFail 400 ("bad chunk size: " ++ sizeLine) (parseInteger 16 32 hex)
      if size < 0 || total + size > toInteger maxBody
        then throwIO (BadRequest 413 "body too big")
        else
          if size == 0
            then do
              skipTrailers
              pure (BS.concat (reverse chunks))
            else do
              chunk <- readBytes input (fromInteger size) >>= orFail 400 "connection closed in the middle of a chunk"
              _ <- readLine input -- the CRLF after each chunk's data
              go (total + size) (chunk : chunks)

    -- Optional trailer headers follow the last chunk, up to a blank line.
    skipTrailers = do
      trailer <- readLine input
      case trailer of
        Just (_ : _) -> skipTrailers
        _ -> pure ()

-- | Reads one line, without its line ending. Lines should end in CRLF, but a bare
-- LF is accepted too. Returns Nothing at the end of the stream if nothing was read.
-- Bytes become characters one for one (ISO-8859-1).
readLine :: Input -> IO (Maybe String)
readLine input = go BS.empty
  where
    go line = do
      bytes <- fill input
      if BS.null bytes
        then
          if BS.null line
            then pure Nothing
            else throwIO (BadRequest 400 "connection closed in the middle of a line")
        else do
          let (before, rest) = BC.break (== '\n') bytes
              line' = line <> before
          if BS.length line' > maxLine
            then throwIO (BadRequest 431 "line too long")
            else
              if BS.null rest
                then writeIORef (inBuffer input) BS.empty >> go line'
                else do
                  writeIORef (inBuffer input) (BS.drop 1 rest)
                  pure (Just (BC.unpack (dropCR line')))

    dropCR line
      | not (BS.null line) && BC.last line == '\r' = BS.init line
      | otherwise = line

-- | Reads exactly n bytes, or returns Nothing if the stream ends first.
readBytes :: Input -> Int -> IO (Maybe ByteString)
readBytes input = go []
  where
    go chunks 0 = pure (Just (BS.concat (reverse chunks)))
    go chunks remaining = do
      bytes <- fill input
      if BS.null bytes
        then pure Nothing
        else do
          let (taken, rest) = BS.splitAt remaining bytes
          writeIORef (inBuffer input) rest
          go (taken : chunks) (remaining - BS.length taken)

-- | The buffered bytes, receiving more if the buffer is empty. Empty at the end of the stream.
fill :: Input -> IO ByteString
fill input = do
  buffered <- readIORef (inBuffer input)
  if not (BS.null buffered)
    then pure buffered
    else do
      received <- timeout (inTimeout input) (recv (inSocket input) 65536)
      case received of
        Nothing -> throwIO IdleTimeout
        Just bytes -> do
          writeIORef (inBuffer input) bytes
          pure bytes

orFail :: Int -> String -> Maybe a -> IO a
orFail status message = maybe (throwIO (BadRequest status message)) pure

-- | Parses an integer the way Java's Long.parseLong and Integer.parseInt do: an
-- optional sign, then digits in the radix, and the value must fit in that many bits.
parseInteger :: Int -> Int -> String -> Maybe Integer
parseInteger radix bits digits = case digits of
  '-' : rest -> inRange . negate =<< unsigned rest
  '+' : rest -> inRange =<< unsigned rest
  _ -> inRange =<< unsigned digits
  where
    unsigned ds
      | not (null ds) && all isRadixDigit ds = Just (foldl (\n d -> n * toInteger radix + toInteger (digitToInt d)) 0 ds)
      | otherwise = Nothing
    isRadixDigit c = isHexDigit c && digitToInt c < radix
    limit = 2 ^ (bits - 1) :: Integer
    inRange n
      | n >= negate limit && n < limit = Just n
      | otherwise = Nothing

lower :: String -> String
lower = map toLower

-- | Trims whitespace from both ends, like Java's String.strip.
strip :: String -> String
strip = dropWhileEnd isWhitespace . dropWhile isWhitespace
  where
    isWhitespace c = c == ' ' || (c >= '\t' && c <= '\r') || (c >= '\x1c' && c <= '\x1f')

-- | Splits on a character like Java's String.split: trailing empty pieces are
-- dropped, but text without the character comes back whole, even when empty.
splitOn :: Char -> String -> [String]
splitOn separator text
  | separator `notElem` text = [text]
  | otherwise = dropWhileEnd null (pieces text)
  where
    pieces str = case break (== separator) str of
      (piece, []) -> [piece]
      (piece, _ : rest) -> piece : pieces rest
