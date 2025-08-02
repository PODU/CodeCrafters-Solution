-- | What we need to know about a single-file torrent, whether it came from a
-- .torrent file or a magnet link.
module Torrent
  ( Torrent (..)
  , Dict
  , fromFile
  , fromInfo
  , pieceCount
  , sizeOfPiece
  , describe
  , sha1
  , hex
  , dictionary
  , field
  , stringField
  , intField
  ) where

import Bencode
import qualified Crypto.Hash.SHA1 as SHA1
import qualified Data.ByteString as B
import Data.ByteString.Builder (Builder, byteString, byteStringHex, char7, intDec, string7, toLazyByteString)
import qualified Data.ByteString.Char8 as BC
import qualified Data.ByteString.Lazy as BL
import Data.Map.Strict (Map)
import qualified Data.Map.Strict as Map
import Failure

data Torrent = Torrent
  { trackerUrl :: !B.ByteString -- raw bytes, normally UTF-8
  , infoHash :: !B.ByteString
  , totalLength :: !Int
  , pieceLength :: !Int
  , pieceHashes :: [B.ByteString]
  }

type Dict = Map B.ByteString BValue

fromFile :: FilePath -> IO Torrent
fromFile path = do
  bytes <- B.readFile path
  metainfo <- dictionary =<< orFail (decode bytes)
  announce <- stringField "announce" metainfo
  info <- dictionary =<< field "info" metainfo
  -- The info hash is the SHA-1 of the info dictionary exactly as bencoded.
  fromInfo announce info (sha1 (encode (BDict info)))

-- | For magnet links, where the info dictionary arrives from a peer instead of a file.
fromInfo :: B.ByteString -> Dict -> B.ByteString -> IO Torrent
fromInfo tracker info hash = do
  pieces <- stringField "pieces" info
  len <- intField "length" info
  pieceLen <- intField "piece length" info
  pure
    Torrent
      { trackerUrl = tracker
      , infoHash = hash
      , totalLength = len
      , pieceLength = pieceLen
      , pieceHashes = chunksOf20 pieces
      }
  where
    chunksOf20 bytes
      | B.null bytes = []
      | otherwise = B.take 20 bytes : chunksOf20 (B.drop 20 bytes)

pieceCount :: Torrent -> Int
pieceCount = length . pieceHashes

-- | Every piece is pieceLength long except the last, which gets whatever is left over.
sizeOfPiece :: Torrent -> Int -> Int
sizeOfPiece torrent index = min (pieceLength torrent) (totalLength torrent - index * pieceLength torrent)

-- | The info command's output, without the final newline.
describe :: Torrent -> Builder
describe torrent =
  string7 "Tracker URL: " <> byteString (trackerUrl torrent) <> newline
    <> string7 "Length: " <> intDec (totalLength torrent) <> newline
    <> string7 "Info Hash: " <> byteStringHex (infoHash torrent) <> newline
    <> string7 "Piece Length: " <> intDec (pieceLength torrent) <> newline
    <> string7 "Piece Hashes:"
    <> foldMap (\h -> newline <> byteStringHex h) (pieceHashes torrent)
  where
    newline = char7 '\n'

sha1 :: B.ByteString -> B.ByteString
sha1 = SHA1.hash

hex :: B.ByteString -> String
hex = BC.unpack . BL.toStrict . toLazyByteString . byteStringHex

dictionary :: BValue -> IO Dict
dictionary (BDict entries) = pure entries
dictionary _ = failure "expected a bencoded dictionary"

field :: String -> Dict -> IO BValue
field name entries = maybe (failure ("missing \"" ++ name ++ "\" key")) pure (Map.lookup (BC.pack name) entries)

stringField :: String -> Dict -> IO B.ByteString
stringField name entries = do
  value <- field name entries
  case value of
    BString bytes -> pure bytes
    _ -> failure ("\"" ++ name ++ "\" isn't a string")

intField :: String -> Dict -> IO Int
intField name entries = do
  value <- field name entries
  case value of
    BInt n -> pure (fromInteger n)
    _ -> failure ("\"" ++ name ++ "\" isn't an integer")
