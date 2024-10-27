{-# LANGUAGE OverloadedStrings #-}

-- | The .git directory, and the object database inside it. Every object is
-- stored as its own zlib-compressed file, named after the SHA-1 of
-- "<type> <size>\0<content>".
module Repository
  ( Repository (..)
  , GitObject (..)
  , openRepository
  , initRepository
  , writeObject
  , hashObject
  , readObject
  , writeRef
  , sha1
  , toHex
  , fromHex
  , fsBytes
  , fsPath
  , failWith
  ) where

import qualified Codec.Compression.Zlib as Zlib
import Control.Exception (evaluate, throwIO)
import Control.Monad (unless)
import qualified Crypto.Hash as Hash
import qualified Data.ByteArray as BA
import qualified Data.ByteString as BS
import qualified Data.ByteString.Char8 as BC
import qualified Data.ByteString.Lazy as BL
import Data.Char (digitToInt)
import qualified GHC.Foreign as Foreign
import GHC.IO.Encoding (getFileSystemEncoding)
import System.Directory (createDirectoryIfMissing, doesFileExist, renameFile)
import System.FilePath (takeDirectory, (</>))
import System.IO (hClose, openBinaryTempFile)

data Repository = Repository
  { workTree :: FilePath
  , gitDirectory :: FilePath
  }

data GitObject = GitObject
  { objectType :: String
  , objectContent :: BS.ByteString
  }

openRepository :: FilePath -> Repository
openRepository dir = Repository dir (dir </> ".git")

initRepository :: Repository -> String -> IO ()
initRepository repo branch = do
  createDirectoryIfMissing True (gitDirectory repo </> "objects")
  createDirectoryIfMissing True (gitDirectory repo </> "refs" </> "heads")
  createDirectoryIfMissing True (gitDirectory repo </> "refs" </> "tags")
  BS.writeFile (gitDirectory repo </> "HEAD") (BC.pack ("ref: refs/heads/" ++ branch ++ "\n"))

-- | Stores an object, if it isn't already there, and returns its hash in hex.
writeObject :: Repository -> String -> BS.ByteString -> IO String
writeObject repo kind content = do
  let stored = withHeader kind content
      hash = toHex (sha1 stored)
      file = objectPath repo hash
  exists <- doesFileExist file
  unless exists $ do
    createDirectoryIfMissing True (takeDirectory file)
    -- Write somewhere else first and move it into place, so a crash can't leave half an object behind.
    (temporary, handle) <- openBinaryTempFile (takeDirectory file) "tmp_obj_"
    BL.hPut handle (Zlib.compress (BL.fromStrict stored))
    hClose handle
    renameFile temporary file
  return hash

-- | The hash an object would get, without storing it.
hashObject :: String -> BS.ByteString -> String
hashObject kind content = toHex (sha1 (withHeader kind content))

readObject :: Repository -> String -> IO GitObject
readObject repo hash = do
  let file = objectPath repo hash
  exists <- if length hash == 40 then doesFileExist file else return False
  unless exists $ failWith ("Not a valid object name " ++ hash)
  compressed <- BS.readFile file
  -- Forced here, so a corrupt file fails inside this call and not somewhere later.
  stored <- evaluate (BL.toStrict (Zlib.decompress (BL.fromStrict compressed)))
  let (kind, rest) = BS.break (== 32) stored
      content = BS.drop 1 (BS.dropWhile (/= 0) rest)
  return (GitObject (BC.unpack kind) content)

writeRef :: Repository -> FilePath -> String -> IO ()
writeRef repo name hash = do
  let ref = gitDirectory repo </> name
  createDirectoryIfMissing True (takeDirectory ref)
  BS.writeFile ref (BC.pack (hash ++ "\n"))

-- | The first two hex digits become a directory, so no one directory ends up with millions of files.
objectPath :: Repository -> String -> FilePath
objectPath repo hash = gitDirectory repo </> "objects" </> take 2 hash </> drop 2 hash

withHeader :: String -> BS.ByteString -> BS.ByteString
withHeader kind content =
  BC.pack (kind ++ " " ++ show (BS.length content)) <> BS.singleton 0 <> content

sha1 :: BS.ByteString -> BS.ByteString
sha1 bytes = BA.convert (Hash.hashWith Hash.SHA1 bytes)

toHex :: BS.ByteString -> String
toHex = concatMap byte . BS.unpack
  where
    byte b = [digit (b `div` 16), digit (b `mod` 16)]
    digit n = "0123456789abcdef" !! fromIntegral n

fromHex :: String -> BS.ByteString
fromHex = BS.pack . go
  where
    go (a : b : rest) = fromIntegral (digitToInt a * 16 + digitToInt b) : go rest
    go _ = []

-- | A file name as the raw bytes the file system stores, which is what Git records.
fsBytes :: FilePath -> IO BS.ByteString
fsBytes path = do
  encoding <- getFileSystemEncoding
  Foreign.withCStringLen encoding path BS.packCStringLen

-- | The reverse of 'fsBytes': raw bytes from a tree back into a path.
fsPath :: BS.ByteString -> IO FilePath
fsPath bytes = do
  encoding <- getFileSystemEncoding
  BS.useAsCStringLen bytes (Foreign.peekCStringLen encoding)

failWith :: String -> IO a
failWith = throwIO . userError
