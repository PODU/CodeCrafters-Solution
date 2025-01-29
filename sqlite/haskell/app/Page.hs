-- | One b-tree page. The page header comes first, then an array of 2-byte
-- pointers to the cells, which live at the far end of the page.
-- Page 1 is special: the 100-byte file header sits in front of its page header.
module Page
  ( Page (..)
  , interiorIndex
  , interiorTable
  , leafIndex
  , leafTable
  , pageType
  , isLeaf
  , cellCount
  , rightMostPointer
  , cellOffset
  , cell
  ) where

import Cursor
import Data.ByteString (ByteString)
import qualified Data.ByteString as BS

data Page = Page
  { pageNumber :: !Int
  , pageData :: !ByteString
  }

interiorIndex, interiorTable, leafIndex, leafTable :: Int
interiorIndex = 0x02
interiorTable = 0x05
leafIndex = 0x0A
leafTable = 0x0D

headerStart :: Page -> Int
headerStart page = if pageNumber page == 1 then 100 else 0

pageType :: Page -> Int
pageType page = fromIntegral (BS.index (pageData page) (headerStart page))

isLeaf :: Page -> Bool
isLeaf page = pageType page == leafTable || pageType page == leafIndex

cellCount :: Page -> Int
cellCount page = evalCursor u16 (pageData page) (headerStart page + 3)

-- | Interior pages point at one more child than they have cells: the right-most one.
rightMostPointer :: Page -> Int
rightMostPointer page = evalCursor u32 (pageData page) (headerStart page + 8)

-- | Where cell i starts, counted from the start of the page (even on page 1).
cellOffset :: Page -> Int -> Int
cellOffset page i = evalCursor u16 (pageData page) (headerStart page + headerSize + 2 * i)
  where
    headerSize = if isLeaf page then 8 else 12

-- | Reads from the start of cell i, and gives back where reading stopped.
cell :: Page -> Int -> Cursor a -> (a, Int)
cell page i cursor = runCursor cursor (pageData page) (cellOffset page i)
