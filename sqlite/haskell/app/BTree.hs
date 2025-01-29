-- | Walks the b-trees that hold tables and indexes.
--
-- Tables are b+trees keyed by rowid: the rows live in the leaves, and interior
-- cells hold a child page plus the largest rowid in that child. Index entries
-- live in interior cells as well as leaves, so a search has to look at both.
module BTree (scanTable, scanIndex, countRows, findRow, searchIndex) where

import Control.Monad (forM_, unless, when)
import Cursor
import Data.ByteString (ByteString)
import qualified Data.ByteString as BS
import Data.Int (Int64)
import Database
import Page
import Records (decode)
import Values (Value (..), compareValues)

-- | Visits every row of a table, in rowid order, with its rowid and payload.
scanTable :: Database -> Int -> (Int64 -> ByteString -> IO ()) -> IO ()
scanTable database rootPage visit = do
  p <- page database rootPage
  forM_ [0 .. cellCount p - 1] $ \i ->
    if isLeaf p
      then do
        let ((size, rowid), start) = cell p i ((,) <$> varint <*> varint)
        readPayload database p start size True >>= visit rowid
      else scanTable database (fst (cell p i u32)) visit
  unless (isLeaf p) $ scanTable database (rightMostPointer p) visit

-- | Visits every entry of an index, in index order, with its payload.
-- A WITHOUT ROWID table is stored this way too.
scanIndex :: Database -> Int -> (ByteString -> IO ()) -> IO ()
scanIndex database rootPage visit = do
  p <- page database rootPage
  let leaf = isLeaf p
  forM_ [0 .. cellCount p - 1] $ \i -> do
    let ((leftChild, size), start) = cell p i ((,) <$> (if leaf then pure 0 else u32) <*> varint)
    -- each cell's subtree comes before the cell's own entry
    unless leaf $ scanIndex database leftChild visit
    readPayload database p start size False >>= visit
  unless leaf $ scanIndex database (rightMostPointer p) visit

-- | Counts rows, or index entries, without decoding any of them.
countRows :: Database -> Int -> IO Int
countRows database rootPage = do
  p <- page database rootPage
  if isLeaf p
    then pure (cellCount p)
    else do
      counts <- mapM (countRows database) (rightMostPointer p : [fst (cell p i u32) | i <- [0 .. cellCount p - 1]])
      -- interior cells of an index hold entries of their own
      pure (sum counts + if pageType p == interiorIndex then cellCount p else 0)

findRow :: Database -> Int -> Int64 -> IO (Maybe ByteString)
findRow database rootPage rowid = page database rootPage >>= descend
  where
    descend p
      | isLeaf p = searchLeaf p 0 (cellCount p - 1)
      | otherwise = page database (child p 0 (cellCount p - 1) (rightMostPointer p)) >>= descend

    -- The row is under the first cell whose key is at least the rowid,
    -- or under the right-most pointer if every key is smaller.
    child p low high best
      | low > high = best
      | key >= rowid = child p low (middle - 1) leftChild
      | otherwise = child p (middle + 1) high best
      where
        middle = (low + high) `div` 2
        ((leftChild, key), _) = cell p middle ((,) <$> u32 <*> varint)

    searchLeaf p low high
      | low > high = pure Nothing
      | otherwise = case compare key rowid of
          EQ -> Just <$> readPayload database p start size True
          LT -> searchLeaf p (middle + 1) high
          GT -> searchLeaf p low (middle - 1)
      where
        middle = (low + high) `div` 2
        ((size, key), start) = cell p middle ((,) <$> varint <*> varint)

-- | Hands over the rowid of every index entry whose first column equals key.
-- Entries are sorted, so whole subtrees that are all too small or all too
-- big get skipped without being read.
searchIndex :: Database -> Int -> Value -> (Int64 -> IO ()) -> IO ()
searchIndex database rootPage key found = do
  p <- page database rootPage
  let leaf = isLeaf p
      go i
        | i >= cellCount p = unless leaf $ searchIndex database (rightMostPointer p) key found
        | otherwise = do
            let ((leftChild, size), start) = cell p i ((,) <$> (if leaf then pure 0 else u32) <*> varint)
            entry <- decode (textEncoding database) <$> readPayload database p start size False
            case entry of
              [] -> go (i + 1)
              first : _ -> case compareValues first key of
                LT -> go (i + 1) -- this entry, and everything to its left, is too small
                ordering -> do
                  unless leaf $ searchIndex database leftChild key found
                  -- GT: everything from here on is too big
                  when (ordering == EQ) $ do
                    found (rowidOf entry)
                    go (i + 1)
  go 0
  where
    -- the last column of an index entry is the rowid
    rowidOf entry = case last entry of
      Integer rowid -> rowid
      _ -> error "index entry doesn't end in a rowid"

-- | Reads a cell's payload. A payload too big for its page keeps only its
-- first part here. The rest goes in a chain of overflow pages, each of
-- which starts with the number of the next one.
readPayload :: Database -> Page -> Int -> Int64 -> Bool -> IO ByteString
readPayload database p start size64 tableLeaf
  | size <= maxLocal = pure (slice start size)
  | otherwise = BS.concat . (slice start local :) <$> overflow (evalCursor u32 (pageData p) (start + local)) (size - local)
  where
    size = fromIntegral size64
    usable = usableSize database
    maxLocal = if tableLeaf then usable - 35 else (usable - 12) * 64 `div` 255 - 23
    -- How much stays on the page comes from this formula in the file format docs.
    minLocal = (usable - 12) * 32 `div` 255 - 23
    local = let l = minLocal + (size - minLocal) `mod` (usable - 4) in if l > maxLocal then minLocal else l
    slice from count = BS.take count (BS.drop from (pageData p))

    overflow number remaining
      | remaining <= 0 = pure []
      | otherwise = do
          next <- page database number
          let chunk = min remaining (usable - 4)
          (BS.take chunk (BS.drop 4 (pageData next)) :) <$> overflow (evalCursor u32 (pageData next) 0) (remaining - chunk)
