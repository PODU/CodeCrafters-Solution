-- | sqlite_schema: the list of tables, indexes, views and triggers. In the Java
-- version this is part of Database, but here it needs BTree, which needs
-- Database, so it gets its own module.
module Schema (SchemaEntry (..), schema) where

import BTree (scanTable)
import Data.IORef (modifyIORef', newIORef, readIORef)
import qualified Data.Text as T
import Database
import Records (decode)
import Values (Value (..))

data SchemaEntry = SchemaEntry
  { entryType :: String
  , entryName :: String
  , entryTableName :: String
  , entryRootPage :: Int
  , entrySql :: Maybe String -- ^ Nothing for SQLite's own indexes, made for UNIQUE constraints
  }

-- | sqlite_schema is an ordinary table whose b-tree is rooted at page 1.
schema :: Database -> IO [SchemaEntry]
schema database = do
  entries <- newIORef []
  scanTable database 1 $ \_ payload ->
    modifyIORef' entries (toEntry (decode (textEncoding database) payload) :)
  reverse <$> readIORef entries
  where
    toEntry row = case take 5 (row ++ repeat Null) of
      [kind, name, tableName, rootPage, sql] ->
        SchemaEntry (text kind) (text name) (text tableName) (number rootPage) (T.unpack <$> sqlText sql)
      _ -> error "unreachable: the row was padded to 5 columns"

    text (Text t) = T.unpack t
    text _ = ""

    number (Integer n) = fromIntegral n
    number _ = 0

    sqlText (Text t) = Just t
    sqlText _ = Nothing
