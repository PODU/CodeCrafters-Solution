-- | Bencode, the format torrent files and trackers use.
--
-- Strings stay raw bytes (they're often binary, like piece hashes), and
-- dictionaries are maps keyed by those bytes. 'Map' keeps keys in byte order,
-- which is the order bencode wants, so re-encoding gives back the exact bytes.
-- The info hash depends on that.
module Bencode
  ( BValue (..)
  , decode
  , decodePrefix
  , encode
  ) where

import qualified Data.ByteString as B
import qualified Data.ByteString.Builder as BB
import qualified Data.ByteString.Char8 as BC
import qualified Data.ByteString.Lazy as BL
import Data.Map.Strict (Map)
import qualified Data.Map.Strict as Map

data BValue
  = BString !B.ByteString
  | BInt !Integer
  | BList [BValue]
  | BDict (Map B.ByteString BValue)
  deriving (Eq, Show)

-- | Decodes exactly one value, with nothing after it.
decode :: B.ByteString -> Either String BValue
decode input = do
  (value, rest) <- decodePrefix input
  if B.null rest
    then Right value
    else Left ("trailing data after bencoded value at byte " ++ show (B.length input - B.length rest))

-- | Decodes one value from the start, and hands back whatever follows it.
-- Some messages have raw bytes after the bencoded part.
decodePrefix :: B.ByteString -> Either String (BValue, B.ByteString)
decodePrefix input = next input
  where
    position rest = B.length input - B.length rest

    next rest = case BC.uncons rest of
      Nothing -> Left "unexpected end of bencoded data"
      Just ('i', after) -> do
        (digits, after') <- readUntil 'e' after
        case BC.readInteger digits of
          Just (n, leftover) | B.null leftover -> Right (BInt n, after')
          _ -> Left ("For input string: \"" ++ BC.unpack digits ++ "\"")
      Just ('l', after) -> list [] after
      Just ('d', after) -> dict Map.empty after
      Just (c, _)
        | c >= '0' && c <= '9' -> do
            (digits, after) <- readUntil ':' rest
            len <- case BC.readInt digits of
              Just (n, leftover) | B.null leftover -> Right n
              _ -> Left ("For input string: \"" ++ BC.unpack digits ++ "\"")
            if len > B.length after
              then Left "string runs past the end of the data"
              else Right (BString (B.take len after), B.drop len after)
        | otherwise -> Left ("unexpected byte '" ++ [c] ++ "' at position " ++ show (position rest))

    list acc rest = case BC.uncons rest of
      Just ('e', after) -> Right (BList (reverse acc), after)
      _ -> do
        (value, after) <- next rest
        list (value : acc) after

    dict acc rest = case BC.uncons rest of
      Just ('e', after) -> Right (BDict acc, after)
      _ -> do
        (key, afterKey) <- next rest
        name <- case key of
          BString bytes -> Right bytes
          _ -> Left ("dictionary key at position " ++ show (position rest) ++ " isn't a string")
        (value, afterValue) <- next afterKey
        dict (Map.insert name value acc) afterValue

    readUntil terminator rest = case BC.elemIndex terminator rest of
      Nothing -> Left "unexpected end of bencoded data"
      Just i -> Right (B.take i rest, B.drop (i + 1) rest)

encode :: BValue -> B.ByteString
encode = BL.toStrict . BB.toLazyByteString . build

build :: BValue -> BB.Builder
build (BString bytes) = BB.intDec (B.length bytes) <> BB.char7 ':' <> BB.byteString bytes
build (BInt n) = BB.char7 'i' <> BB.integerDec n <> BB.char7 'e'
build (BList items) = BB.char7 'l' <> foldMap build items <> BB.char7 'e'
build (BDict entries) =
  BB.char7 'd' <> Map.foldMapWithKey (\key value -> build (BString key) <> build value) entries <> BB.char7 'e'
