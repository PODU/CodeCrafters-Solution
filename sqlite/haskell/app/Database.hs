-- | A SQLite database file, opened read-only. See https://www.sqlite.org/fileformat.html
module Database
  ( Database (..)
  , withDatabase
  , page
  ) where

import Control.Exception (bracket, onException)
import Control.Monad (unless, when)
import Cursor
import qualified Data.ByteString as BS
import qualified Data.ByteString.Char8 as BC
import Data.IORef (IORef, atomicModifyIORef', newIORef, readIORef)
import Data.IntMap.Strict (IntMap)
import qualified Data.IntMap.Strict as IntMap
import Page (Page (..))
import Records (TextEncoding (..))
import System.IO (Handle, IOMode (ReadMode), SeekMode (AbsoluteSeek), hClose, hSeek, openBinaryFile)

data Database = Database
  { dbFile :: Handle
  , pageSize :: Int
  , usableSize :: Int -- ^ the page size minus the bytes some extensions reserve at the end of each page
  , textEncoding :: TextEncoding
  , dbCache :: IORef Cache
  }

-- | Lookups by rowid keep coming back to the same few interior pages, so keep
-- the most recently used pages around. Each page remembers when it was last
-- used (a tick of the clock), and a second map from tick to page number finds
-- the one used longest ago.
data Cache = Cache !(IntMap (Int, Page)) !(IntMap Int) !Int

cachePages :: Cache -> IntMap (Int, Page)
cachePages (Cache pages _ _) = pages

cacheLimit :: Int
cacheLimit = 256

withDatabase :: FilePath -> (Database -> IO a) -> IO a
withDatabase path = bracket (open path) (hClose . dbFile)

open :: FilePath -> IO Database
open path = do
  file <- openBinaryFile path ReadMode
  header <- BS.hGet file 100 `onException` hClose file
  unless (BS.length header == 100 && BC.pack "SQLite format 3\0" `BS.isPrefixOf` header) $ do
    hClose file
    ioError (userError "file is not a database")
  let size = evalCursor u16 header 16
      size' = if size == 1 then 65536 else size -- 65536 doesn't fit in two bytes, so it's stored as 1
      encoding = case evalCursor u32 header 56 of
        2 -> Utf16le
        3 -> Utf16be
        _ -> Utf8
  cache <- newIORef (Cache IntMap.empty IntMap.empty 0)
  pure
    Database
      { dbFile = file
      , pageSize = size'
      , usableSize = size' - fromIntegral (BS.index header 20)
      , textEncoding = encoding
      , dbCache = cache
      }

-- | Pages are numbered from 1.
page :: Database -> Int -> IO Page
page database number = do
  cached <- IntMap.lookup number . cachePages <$> readIORef (dbCache database)
  case cached of
    Just (_, found) -> remember found >> pure found
    Nothing -> do
      hSeek (dbFile database) AbsoluteSeek (fromIntegral (number - 1) * fromIntegral (pageSize database))
      contents <- BS.hGet (dbFile database) (pageSize database)
      when (BS.length contents < pageSize database) $
        ioError (userError ("page " ++ show number ++ " is past the end of the file"))
      let loaded = Page number contents
      remember loaded
      pure loaded
  where
    remember p = atomicModifyIORef' (dbCache database) (\cache -> (touch p cache, ()))

-- | Marks a page as just used, adding it if it's new, and drops the oldest if there are too many.
touch :: Page -> Cache -> Cache
touch p (Cache pages byTick clock) -- byTick: page numbers by when they were last used
  | IntMap.size pages' > cacheLimit = case IntMap.minViewWithKey byTick' of
      Just ((_, oldest), rest) -> Cache (IntMap.delete oldest pages') rest (clock + 1)
      Nothing -> Cache pages' byTick' (clock + 1)
  | otherwise = Cache pages' byTick' (clock + 1)
  where
    number = pageNumber p
    previous = maybe byTick (\(tick, _) -> IntMap.delete tick byTick) (IntMap.lookup number pages)
    pages' = IntMap.insert number (clock, p) pages
    byTick' = IntMap.insert clock number previous
