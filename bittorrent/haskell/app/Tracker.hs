-- | Asks an HTTP tracker which peers have the torrent.
module Tracker
  ( peers
  , describe
  ) where

import Bencode
import Control.Exception (try)
import qualified Data.ByteString as B
import qualified Data.ByteString.Char8 as BC
import qualified Data.ByteString.Lazy as BL
import Data.Char (isAsciiLower, isAsciiUpper, isDigit)
import Data.List (intercalate)
import qualified Data.Map.Strict as Map
import Failure
import Network.HTTP.Client hiding (host, port)
import Network.HTTP.Client.TLS (newTlsManagerWith, tlsManagerSettings)
import Network.HTTP.Types.Status (statusCode)
import PeerConnection (Peer, ourPeerId)
import Text.Printf (printf)
import Torrent (dictionary)

peers :: B.ByteString -> B.ByteString -> Int -> IO [Peer]
peers tracker hash bytesLeft = do
  let query =
        "info_hash=" ++ percentEncode hash
          ++ "&peer_id=" ++ BC.unpack ourPeerId
          ++ "&port=6881&uploaded=0&downloaded=0"
          ++ "&left=" ++ show bytesLeft
          ++ "&compact=1"
      url = utf8String tracker
      separator = if '?' `elem` url then "&" else "?"
  body <- get (url ++ separator ++ query)
  answer <- dictionary =<< orFail (decode body)
  case (Map.lookup (BC.pack "failure reason") answer, Map.lookup (BC.pack "peers") answer) of
    (Just (BString reason), _) -> failure ("tracker refused: " ++ utf8String reason)
    (_, Just (BString compact)) -> pure (decodeCompactPeers compact)
    _ -> failure "tracker's answer has no compact peer list"

get :: String -> IO B.ByteString
get url = do
  -- The TLS manager also handles plain http: URLs.
  manager <- newTlsManagerWith tlsManagerSettings {managerResponseTimeout = responseTimeoutMicro 20000000}
  request <- either unreachable pure =<< try (parseRequest url)
  result <- try (httpLbs request manager)
  case result of
    Left e -> unreachable e
    Right response
      | statusCode (responseStatus response) == 200 -> pure (BL.toStrict (responseBody response))
      | otherwise -> failure ("tracker answered with HTTP " ++ show (statusCode (responseStatus response)))

unreachable :: HttpException -> IO a
unreachable (HttpExceptionRequest _ content) = failure ("can't reach the tracker: " ++ show content)
unreachable e = failure ("can't reach the tracker: " ++ show e)

-- | Compact format: 6 bytes per peer, a 4-byte IPv4 address then a 2-byte big-endian port.
decodeCompactPeers :: B.ByteString -> [Peer]
decodeCompactPeers compact
  | B.length compact < 6 = []
  | otherwise =
      let byte i = fromIntegral (B.index compact i) :: Int
       in (intercalate "." (map (show . byte) [0 .. 3]), byte 4 * 256 + byte 5) : decodeCompactPeers (B.drop 6 compact)

-- | URL-encodes raw bytes. The info hash is binary, so it can't go in as text.
percentEncode :: B.ByteString -> String
percentEncode = concatMap encodeByte . BC.unpack
  where
    encodeByte c
      | isAsciiLower c || isAsciiUpper c || isDigit c || c `elem` "-_.~" = [c]
      | otherwise = printf "%%%02X" (fromEnum c)

describe :: Peer -> String
describe (host, port) = host ++ ":" ++ show port
