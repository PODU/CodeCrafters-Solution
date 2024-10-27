{-# LANGUAGE OverloadedStrings #-}

-- | Writes .git/index, the staging area, after a checkout. Without it, real git
-- thinks every file was deleted. Format: https://git-scm.com/docs/index-format (version 2).
module Index
  ( IndexEntry (..)
  , writeIndex
  ) where

import qualified Data.ByteString as BS
import qualified Data.ByteString.Builder as B
import qualified Data.ByteString.Char8 as BC
import qualified Data.ByteString.Lazy as BL
import Data.List (sortOn)
import Numeric (readOct)
import Repository
import System.FilePath ((</>))

data IndexEntry = IndexEntry
  { indexPath :: BS.ByteString
  , indexMode :: BS.ByteString
  , indexHash :: String
  , indexSize :: Int
  }

writeIndex :: Repository -> [IndexEntry] -> IO ()
writeIndex repo entries = do
  let sorted = sortOn indexPath entries
      body =
        BL.toStrict . B.toLazyByteString $
          mconcat
            [ B.string7 "DIRC"
            , B.word32BE 2
            , B.word32BE (fromIntegral (length sorted))
            , foldMap encode sorted
            ]
  -- The file ends with a checksum of everything before it.
  BS.writeFile (gitDirectory repo </> "index") (body <> sha1 body)
  where
    encode entry =
      let name = indexPath entry
          padding = 8 - ((62 + BS.length name) `mod` 8)
       in mconcat
            [ -- ctime, mtime, device and inode are left at zero. Git sees the stat
              -- data doesn't match, checks the contents instead, and fills it in.
              B.byteString (BS.replicate 24 0)
            , B.word32BE (octal (indexMode entry))
            , B.word32BE 0 -- uid
            , B.word32BE 0 -- gid
            , B.word32BE (fromIntegral (indexSize entry))
            , B.byteString (fromHex (indexHash entry))
            , B.word16BE (fromIntegral (min (BS.length name) 0xFFF))
            , B.byteString name
            , -- Each entry is NUL-padded to a multiple of 8 bytes, with at least one NUL.
              B.byteString (BS.replicate padding 0)
            ]
    octal mode = case readOct (BC.unpack mode) of
      [(value, "")] -> value
      _ -> 0
