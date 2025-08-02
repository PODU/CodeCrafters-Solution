-- | A magnet link: @magnet:?xt=urn:btih:<hex info hash>&dn=<name>&tr=<tracker url>@
module Magnet
  ( Magnet (..)
  , parse
  ) where

import Control.Monad (foldM)
import qualified Data.ByteString as B
import qualified Data.ByteString.Char8 as BC
import Data.Char (digitToInt, isHexDigit)
import Data.List (stripPrefix)
import Failure

data Magnet = Magnet
  { infoHash :: !B.ByteString
  , name :: Maybe B.ByteString
  , trackerUrl :: Maybe B.ByteString -- raw bytes, normally UTF-8
  }

hashPrefix :: String
hashPrefix = "urn:btih:"

-- | Takes the link as raw bytes, the way it came in on the command line.
parse :: B.ByteString -> IO Magnet
parse link = case B.stripPrefix (BC.pack "magnet:?") link of
  Nothing -> failure ("not a magnet link: " ++ utf8String link)
  Just parameters -> do
    (hash, magnet) <- foldM remember (Nothing, Magnet B.empty Nothing Nothing) (BC.split '&' parameters)
    case hash of
      Nothing -> failure "magnet link has no xt=urn:btih: info hash"
      Just bytes -> pure magnet {infoHash = bytes}
  where
    remember (hash, magnet) parameter =
      case BC.break (== '=') parameter of
        (key, rest) | not (B.null rest) -> do
          let value = decodeWwwForm (B.drop 1 rest)
          case BC.unpack key of
            "xt" | Just hexHash <- stripPrefix hashPrefix (BC.unpack value) -> do
              bytes <- orFail (decodeHex hexHash)
              pure (Just bytes, magnet)
            "dn" -> pure (hash, magnet {name = Just value})
            -- We only use the first tracker.
            "tr" | Nothing <- trackerUrl magnet -> pure (hash, magnet {trackerUrl = Just value})
            _ -> pure (hash, magnet)
        _ -> pure (hash, magnet)

-- | Undoes form encoding: + is a space, and %XX is the byte XX.
decodeWwwForm :: B.ByteString -> B.ByteString
decodeWwwForm = BC.pack . go . BC.unpack
  where
    go ('+' : rest) = ' ' : go rest
    go ('%' : a : b : rest)
      | isHexDigit a && isHexDigit b = toEnum (digitToInt a * 16 + digitToInt b) : go rest
    go (c : rest) = c : go rest
    go [] = []

decodeHex :: String -> Either String B.ByteString
decodeHex text
  | odd (length text) || not (all isHexDigit text) = Left ("info hash isn't hex: " ++ text)
  | otherwise = Right (B.pack (pairs text))
  where
    pairs (a : b : rest) = fromIntegral (digitToInt a * 16 + digitToInt b) : pairs rest
    pairs _ = []
