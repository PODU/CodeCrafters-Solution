-- | Runs a SELECT against one table, using an index when the WHERE clause allows it.
module Query (QueryError (..), run) where

import BTree
import Control.Applicative ((<|>))
import Control.Exception (Exception, throwIO)
import Control.Monad (forM_, unless, when)
import Data.ByteString (ByteString)
import Data.ByteString.Builder (Builder, charUtf8, intDec)
import Data.Foldable (traverse_)
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.Int (Int64)
import Data.List (findIndex)
import Data.Maybe (fromMaybe, isJust)
import qualified Data.Text as T
import Data.Text.Encoding (encodeUtf8Builder)
import Database
import Records (decode)
import Schema
import Sql
import Values

-- | For mistakes in the query itself, like a table that doesn't exist.
newtype QueryError = QueryError String

instance Show QueryError where
  show (QueryError message) = message

instance Exception QueryError

run :: Database -> Select -> IO Builder
run database query = do
  entries <- schema database
  table <- case filter (\entry -> entryType entry == "table" && sameName (entryTableName entry) (selectTable query)) entries of
    entry : _ -> pure entry
    [] -> throwIO (QueryError ("no such table: " ++ selectTable query))
  definition <- either (throwIO . QueryError) pure (parseCreateTable (fromMaybe "" (entrySql table)))

  let columns = concatMap (expandStar definition) (selectColumns query)
  case concatMap (unknownColumns definition) (columns ++ maybe [] pure (selectWhere query)) of
    column : _ -> throwIO (QueryError ("no such column: " ++ column))
    [] -> pure ()

  -- COUNT(*) on its own: no need to look at the rows themselves.
  let counting = any isCountStar columns
  when (counting && length columns > 1) $
    throwIO (QueryError "COUNT(*) can't be mixed with other columns here")
  if counting && not (isJust (selectWhere query))
    then (\count -> intDec count <> charUtf8 '\n') <$> countRows database (entryRootPage table)
    else do
      count <- newIORef (0 :: Int64)
      output <- newIORef mempty
      let limit = fromMaybe maxBound (selectLimit query)
      forEachCandidate database entries table definition (selectWhere query) $ \rowid payload -> do
        seen <- readIORef count
        let row = Row rowid (declaredOrder definition (decode (textEncoding database) payload)) definition
            matches = maybe True (isTrue . evaluate row) (selectWhere query)
        when (seen < limit && matches) $ do
          modifyIORef' count (+ 1)
          unless counting $ do
            let line = T.intercalate (T.pack "|") (map (format . evaluate row) columns)
            line `seq` modifyIORef' output (<> encodeUtf8Builder line <> charUtf8 '\n')
      if counting
        then (\n -> intDec (fromIntegral n) <> charUtf8 '\n') <$> readIORef count
        else readIORef output
  where
    isCountStar CountStar = True
    isCountStar _ = False

-- | Visits the rows that might match. With an index on a column the WHERE
-- clause pins to one value, that's only the rows the index points at.
-- Otherwise it's every row in the table.
--
-- A WITHOUT ROWID table is itself an index with no rowids, and other indexes
-- on it point at its key rather than a rowid, so it always gets read in full.
forEachCandidate :: Database -> [SchemaEntry] -> SchemaEntry -> CreateTable -> Maybe Expr -> (Int64 -> ByteString -> IO ()) -> IO ()
forEachCandidate database entries table definition whereClause visit = case usable of
  _ | isJust (tablePrimaryKey definition) -> scanIndex database (entryRootPage table) (visit 0)
  (index, key) : _ -> do
    found <- newIORef []
    searchIndex database (entryRootPage index) key (\rowid -> modifyIORef' found (rowid :))
    rowids <- reverse <$> readIORef found
    forM_ rowids $ \rowid ->
      findRow database (entryRootPage table) rowid >>= traverse_ (visit rowid)
  [] -> scanTable database (entryRootPage table) visit
  where
    usable =
      [ (entry, key)
      | entry <- entries
      , entryType entry == "index"
      , sameName (entryTableName entry) (entryTableName table)
      , Just sql <- [entrySql entry] -- indexes without SQL are SQLite's own, for UNIQUE constraints
      , Right index <- [parseCreateIndex sql] -- a Left is an index on an expression, which the parser doesn't follow
      , not (indexPartial index)
      , column : _ <- [indexColumns index]
      , Just key <- [whereClause >>= equalityKey column]
      ]

-- | If every matching row must have column = some literal, returns that literal.
-- That holds for "column = literal" on its own, or as one side of an AND.
--
-- Text keys only: the index stores numbers and text differently, and a
-- numeric literal against a text column would need type conversions.
equalityKey :: String -> Expr -> Maybe Value
equalityKey column expr = case expr of
  Binary And left right -> equalityKey column left <|> equalityKey column right
  Binary Equal (Column name) (Literal (Text value)) | sameName name column -> Just (Text value)
  Binary Equal (Literal (Text value)) (Column name) | sameName name column -> Just (Text value)
  _ -> Nothing

expandStar :: CreateTable -> Expr -> [Expr]
expandStar definition Star = map Column (tableColumns definition)
expandStar _ column = [column]

unknownColumns :: CreateTable -> Expr -> [String]
unknownColumns definition expr = case expr of
  Column name
    | isJust (columnIndex definition name) -> []
    | isRowidName name && not (isJust (tablePrimaryKey definition)) -> []
    | otherwise -> [name]
  Binary _ left right -> unknownColumns definition left ++ unknownColumns definition right
  _ -> []

isRowidName :: String -> Bool
isRowidName name = any (sameName name) ["rowid", "oid", "_rowid_"]

columnIndex :: CreateTable -> String -> Maybe Int
columnIndex definition name = findIndex (sameName name) (tableColumns definition)

data Row = Row Int64 [Value] CreateTable

-- | A column's value, with the INTEGER PRIMARY KEY column filled in from the rowid.
get :: Row -> String -> Value
get (Row rowid values definition) name = case columnIndex definition name of
  Nothing -> Integer rowid -- unknownColumns already made sure this is rowid, oid or _rowid_
  Just index
    | Just index == tableRowidAlias definition -> Integer rowid
    | otherwise -> case drop index values of
        -- Rows written before an ALTER TABLE ADD COLUMN are short the new columns.
        [] -> Null
        Integer whole : _ | isReal definition index -> Real (fromIntegral whole)
        value : _ -> value

-- | Booleans come out as 1, 0 or NULL (unknown), as in SQL.
evaluate :: Row -> Expr -> Value
evaluate row expr = case expr of
  Column name -> get row name
  Literal value -> value
  Binary And left right ->
    let a = evaluate row left
        b = evaluate row right
     in if isFalse a || isFalse b then Integer 0 else if isNull a || isNull b then Null else Integer 1
  Binary Or left right ->
    let a = evaluate row left
        b = evaluate row right
     in if isTrue a || isTrue b then Integer 1 else if isNull a || isNull b then Null else Integer 0
  Binary operator left right -> compareWith operator (evaluate row left) (evaluate row right)
  _ -> error ("can't evaluate " ++ show expr ++ " per row")
  where
    isFalse value = not (isNull value) && not (isTrue value)

compareWith :: Operator -> Value -> Value -> Value
compareWith _ Null _ = Null -- anything compared with NULL is unknown
compareWith _ _ Null = Null
compareWith operator a b = if test (compareLoosely a b) then Integer 1 else Integer 0
  where
    test ordering = case operator of
      Equal -> ordering == EQ
      NotEqual -> ordering /= EQ
      Less -> ordering == LT
      LessOrEqual -> ordering /= GT
      Greater -> ordering == GT
      GreaterOrEqual -> ordering /= LT
      _ -> error ("not a comparison: " ++ show operator)

isNull :: Value -> Bool
isNull Null = True
isNull _ = False

isTrue :: Value -> Bool
isTrue value = case value of
  Integer n -> n /= 0
  Real d -> d /= 0
  Text t -> maybe False (/= 0) (readDouble (T.unpack (T.strip t)))
  _ -> False
