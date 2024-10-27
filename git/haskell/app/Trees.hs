{-# LANGUAGE OverloadedStrings #-}

-- | Tree objects: a directory listing of names, modes and the hashes of what they point to.
module Trees
  ( Entry (..)
  , isTree
  , parseTree
  , writeTree
  , checkout
  ) where

import Control.Monad (forM, when)
import qualified Data.ByteString as BS
import Data.List (sortOn)
import Data.Maybe (catMaybes)
import Index (IndexEntry (..))
import Repository
import System.Directory
import System.FilePath ((</>))
import System.Info (os)

data Entry = Entry
  { entryMode :: BS.ByteString
  , entryName :: BS.ByteString
  , entryHash :: String
  }

directoryMode, fileMode, executableMode, symlinkMode, submoduleMode :: BS.ByteString
directoryMode = "40000"
fileMode = "100644"
executableMode = "100755"
symlinkMode = "120000"
submoduleMode = "160000"

isTree :: Entry -> Bool
isTree entry = entryMode entry == directoryMode

-- | Entries are "<mode> <name>\0<20 raw hash bytes>", back to back with no separators.
parseTree :: BS.ByteString -> [Entry]
parseTree bytes
  | BS.null bytes = []
  | otherwise =
      let (mode, afterMode) = BS.break (== 32) bytes
          (name, afterName) = BS.break (== 0) (BS.drop 1 afterMode)
          hash = BS.take 20 (BS.drop 1 afterName)
       in Entry mode name (toHex hash) : parseTree (BS.drop 21 afterName)

-- | Snapshots a directory as a tree, writing blobs and subtrees as it goes.
-- Returns Nothing for a directory with nothing to store: Git can't record empty directories.
writeTree :: Repository -> FilePath -> IO (Maybe String)
writeTree repo directory = do
  names <- listDirectory directory
  entries <- catMaybes <$> mapM entryFor (filter (/= ".git") names)
  if null entries
    then return Nothing
    else Just <$> writeObject repo "tree" (serialize entries)
  where
    entryFor :: FilePath -> IO (Maybe Entry)
    entryFor name = do
      let path = directory </> name
      nameBytes <- fsBytes name
      isLink <- pathIsSymbolicLink path
      if isLink
        then do
          target <- getSymbolicLinkTarget path >>= fsBytes
          Just . Entry symlinkMode nameBytes <$> writeObject repo "blob" target
        else do
          isDirectory <- doesDirectoryExist path
          if isDirectory
            then fmap (Entry directoryMode nameBytes) <$> writeTree repo path
            else do
              content <- BS.readFile path
              executableFile <- isExecutable path
              let mode = if executableFile then executableMode else fileMode
              Just . Entry mode nameBytes <$> writeObject repo "blob" content

-- | Only trusts the execute bit where the file system really has one. Git on Windows ignores it too.
isExecutable :: FilePath -> IO Bool
isExecutable path
  | os == "mingw32" = return False
  | otherwise = executable <$> getPermissions path

-- | Git sorts by name, but compares a directory as if its name ended in "/".
-- So "foo.txt" sorts before the directory "foo", because '.' comes before '/'.
serialize :: [Entry] -> BS.ByteString
serialize entries = BS.concat (map encode (sortOn sortKey entries))
  where
    sortKey entry = if isTree entry then entryName entry <> "/" else entryName entry
    encode entry =
      BS.concat [entryMode entry, " ", entryName entry, BS.singleton 0, fromHex (entryHash entry)]

-- | Recreates a tree's files under a directory, and returns each one for the
-- index. Used by clone to check out the work tree.
checkout :: Repository -> String -> FilePath -> BS.ByteString -> IO [IndexEntry]
checkout repo treeHash directory prefix = do
  createDirectoryIfMissing True directory
  tree <- readObject repo treeHash
  concat <$> forM (parseTree (objectContent tree)) checkoutEntry
  where
    checkoutEntry :: Entry -> IO [IndexEntry]
    checkoutEntry entry = do
      name <- fsPath (entryName entry)
      let target = directory </> name
          path = prefix <> entryName entry
          mode = entryMode entry
          hash = entryHash entry
      if mode == directoryMode
        then checkout repo hash target (path <> "/")
        else
          if mode == symlinkMode
            then do
              link <- objectContent <$> readObject repo hash
              linkPath <- fsPath link
              createFileLink linkPath target
              return [IndexEntry path mode hash (BS.length link)]
            else
              if mode == submoduleMode
                then do
                  createDirectoryIfMissing True target -- a submodule: just leave an empty directory
                  return [IndexEntry path mode hash 0]
                else do
                  content <- objectContent <$> readObject repo hash
                  BS.writeFile target content
                  when (mode == executableMode) $ do
                    permissions <- getPermissions target
                    setPermissions target (setOwnerExecutable True permissions)
                  return [IndexEntry path mode hash (BS.length content)]
