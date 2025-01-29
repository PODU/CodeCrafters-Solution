-- | A small hand-written SQL parser. It knows SELECT ... FROM ... WHERE ... LIMIT,
-- plus enough of CREATE TABLE and CREATE INDEX to read the schema.
module Sql
  ( Expr (..)
  , Operator (..)
  , Select (..)
  , CreateTable (..)
  , CreateIndex (..)
  , isReal
  , declaredOrder
  , sameName
  , parseSelect
  , parseCreateTable
  , parseCreateIndex
  ) where

import Control.Monad (ap, liftM, unless, void, when)
import Data.Char (isAlpha, isAlphaNum, isDigit, isSpace, toLower, toUpper)
import Data.Int (Int64)
import Data.List (elemIndex, findIndex, isInfixOf, isPrefixOf, sortOn)
import Data.Maybe (fromMaybe)
import qualified Data.Text as T
import Text.Read (readMaybe)
import Values (Value (..), readNumber)

data Expr
  = Column String
  | Literal Value
  | Binary Operator Expr Expr
  | CountStar
  | Star
  deriving (Show)

data Operator = Or | And | Equal | NotEqual | Less | LessOrEqual | Greater | GreaterOrEqual
  deriving (Eq, Show)

data Select = Select
  { selectColumns :: [Expr]
  , selectTable :: String
  , selectWhere :: Maybe Expr
  , selectLimit :: Maybe Int64
  }

-- | The columns of a table, in the order they're stored, with their declared
-- types ("" if none). The rowid alias is the INTEGER PRIMARY KEY column, if
-- there is one. That column is stored as NULL, because its real value is the rowid.
--
-- The primary key is only there for a WITHOUT ROWID table: its key columns, in
-- key order. Such a table has no rowid and is stored as an index, with each
-- record holding the key columns first and then the rest.
data CreateTable = CreateTable
  { tableName :: String
  , tableColumns :: [String]
  , tableTypes :: [String]
  , tableRowidAlias :: Maybe Int
  , tablePrimaryKey :: Maybe [Int]
  }

-- | Puts a WITHOUT ROWID table's values back in the order the columns were declared.
declaredOrder :: CreateTable -> [a] -> [a]
declaredOrder table values = case tablePrimaryKey table of
  Nothing -> values
  -- Short rows are only ever short columns from the end, so this stays a prefix.
  Just key ->
    let stored = key ++ filter (`notElem` key) [0 .. length (tableColumns table) - 1]
     in map snd (sortOn fst (zip stored values))

-- | SQLite stores a whole-number REAL as an integer to save space, and
-- turns it back into a REAL when reading. A column has REAL affinity
-- when its type mentions REAL, FLOA or DOUB, and not INT.
-- https://www.sqlite.org/datatype3.html#determination_of_column_affinity
isReal :: CreateTable -> Int -> Bool
isReal table column
  | any (`isInfixOf` declared) ["INT", "CHAR", "CLOB", "TEXT", "BLOB"] = False
  | otherwise = any (`isInfixOf` declared) ["REAL", "FLOA", "DOUB"]
  where
    declared = map toUpper (tableTypes table !! column)

-- | Partial means the index has a WHERE clause of its own, so it only covers some rows.
data CreateIndex = CreateIndex
  { indexName :: String
  , indexTable :: String
  , indexColumns :: [String]
  , indexPartial :: Bool
  }

sameName :: String -> String -> Bool
sameName a b = map toLower a == map toLower b

-- | Word is a keyword or a bare name, Quoted a name in "", `` or [] quotes.
data Kind = Word | Quoted | StringToken | NumberToken | Symbol | End
  deriving (Eq)

data Token = Token {tokenKind :: Kind, tokenText :: String}

is :: String -> Token -> Bool
is keyword (Token kind text) = (kind == Word || kind == Symbol) && sameName text keyword

isName :: Token -> Bool
isName token = tokenKind token == Word || tokenKind token == Quoted

tokenize :: String -> Either String [Token]
tokenize sql = go sql
  where
    go [] = Right [Token End ""]
    go s@(c : rest)
      | isSpace c = go rest
      | "--" `isPrefixOf` s = go (dropWhile (/= '\n') s)
      | c `elem` "'\"`[" = do
          (text, after) <- quoted c (if c == '[' then ']' else c) rest ""
          (Token (if c == '\'' then StringToken else Quoted) text :) <$> go after
      | isDigit c || (c == '.' && startsWithDigit rest) =
          let (digits, after) = span (\d -> isAlphaNum d || d == '.') s
           in (Token NumberToken digits :) <$> go after
      | isAlpha c || c == '_' =
          let (word, after) = span (\d -> isAlphaNum d || d == '_' || d == '$') s
           in (Token Word word :) <$> go after
      | otherwise = case s of
          a : b : after | [a, b] `elem` ["<=", ">=", "<>", "!=", "=="] -> (Token Symbol [a, b] :) <$> go after
          _ -> (Token Symbol [c] :) <$> go rest

    startsWithDigit (d : _) = isDigit d
    startsWithDigit [] = False

    quoted open close input text = case input of
      [] -> Left ("unterminated " ++ [open] ++ " in: " ++ sql)
      d : more
        -- A doubled quote stands for one quote character.
        | d == close, close /= ']', d2 : more2 <- more, d2 == close -> quoted open close more2 (close : text)
        | d == close -> Right (reverse text, more)
        | otherwise -> quoted open close more (d : text)

-- | Parses from a list of tokens, which always ends with an End token.
newtype Parser a = Parser {runParser :: [Token] -> Either String (a, [Token])}

instance Functor Parser where
  fmap = liftM

instance Applicative Parser where
  pure x = Parser $ \tokens -> Right (x, tokens)
  (<*>) = ap

instance Monad Parser where
  Parser m >>= k = Parser $ \tokens -> do
    (x, rest) <- m tokens
    runParser (k x) rest

parseWith :: Parser a -> String -> Either String a
parseWith parser sql = tokenize sql >>= fmap fst . runParser parser

parseSelect :: String -> Either String Select
parseSelect = parseWith (select <* finish)

parseCreateTable :: String -> Either String CreateTable
parseCreateTable = parseWith createTable

parseCreateIndex :: String -> Either String CreateIndex
parseCreateIndex = parseWith createIndex

select :: Parser Select
select = do
  expect "SELECT"
  columns <- commaSeparated resultColumn
  expect "FROM"
  table <- name
  whereClause <- optional "WHERE" expression
  limit <- optional "LIMIT" $ do
    text <- expectNumber
    maybe (failNear ("expected a whole number, not " ++ text)) pure (readMaybe text)
  pure (Select columns table whereClause limit)

resultColumn :: Parser Expr
resultColumn = do
  star <- accept "*"
  tokens <- peekAll
  case tokens of
    _ | star -> pure Star
    count : open : _ | is "COUNT" count && is "(" open -> do
      advance >> advance
      expect "*"
      expect ")"
      pure CountStar
    _ -> do
      column <- expression
      aliased <- accept "AS"
      when aliased (void name) -- aliases don't show up in the output, so there's nothing to keep
      pure column

-- Precedence, loosest first: OR, AND, comparisons.

expression :: Parser Expr
expression = and' >>= loop
  where
    loop left = do
      more <- accept "OR"
      if more then (Binary Or left <$> and') >>= loop else pure left

and' :: Parser Expr
and' = comparison >>= loop
  where
    loop left = do
      more <- accept "AND"
      if more then (Binary And left <$> comparison) >>= loop else pure left

comparison :: Parser Expr
comparison = do
  left <- primary
  token <- peek
  case lookup (tokenText token) operators of
    Just operator | tokenKind token == Symbol -> advance >> Binary operator left <$> primary
    _ -> pure left
  where
    operators =
      [ ("=", Equal)
      , ("==", Equal)
      , ("!=", NotEqual)
      , ("<>", NotEqual)
      , ("<=", LessOrEqual)
      , (">=", GreaterOrEqual)
      , ("<", Less)
      , (">", Greater)
      ]

primary :: Parser Expr
primary = do
  token <- peek
  case tokenKind token of
    _ | is "(" token -> advance >> expression <* expect ")"
    _ | is "-" token -> advance >> Literal . negateNumber <$> (expectNumber >>= number)
    StringToken -> advance >> pure (Literal (Text (T.pack (tokenText token))))
    NumberToken -> advance >> Literal <$> number (tokenText token)
    _ | is "NULL" token -> advance >> pure (Literal Null)
    _ -> do
      column <- name
      dotted <- accept "."
      -- table.column: there's only ever one table, so drop its name
      if dotted then Column <$> name else pure (Column column)
  where
    negateNumber (Integer n) = Integer (negate n)
    negateNumber (Real d) = Real (negate d)
    negateNumber value = value

number :: String -> Parser Value
number text = maybe (failNear ("malformed number " ++ text)) pure (readNumber text)

-- | CREATE TABLE name (column type constraints..., table constraints...)
-- Constraints are skipped, except to spot the INTEGER PRIMARY KEY.
createTable :: Parser CreateTable
createTable = do
  expect "CREATE"
  temp <- accept "TEMP"
  unless temp (void (accept "TEMPORARY"))
  expect "TABLE"
  skipIfNotExists
  table <- qualifiedName
  expect "("
  definitions <- commaSeparated definitionTokens
  expect ")"
  -- Table options come after the closing bracket, as in ") WITHOUT ROWID, STRICT".
  withoutRowid <- withoutRowidOption <$> peekAll
  let (columns, types, rowidAlias, _, key) = foldl define ([], [], Nothing, [], []) definitions
      keyIndexes = [index | column <- key, Just index <- [findIndex (sameName column) columns]]
  -- Without a rowid, there's nothing for an INTEGER PRIMARY KEY to stand in for.
  pure $
    if withoutRowid
      then CreateTable table columns types Nothing (Just keyIndexes)
      else CreateTable table columns types rowidAlias Nothing
  where
    define (columns, types, rowidAlias, integerColumns, key) definition = case definition of
      first : rest
        | any (`is` first) ["CONSTRAINT", "PRIMARY", "UNIQUE", "CHECK", "FOREIGN"] ->
            -- A table constraint. PRIMARY KEY (x) makes x the rowid, if x is an INTEGER column.
            let rowidAlias' = case rest of
                  [_, _, column, _]
                    | is "PRIMARY" first && tokenText column `elem` integerColumns ->
                        elemIndex (tokenText column) columns
                  _ -> rowidAlias
             in (columns, types, rowidAlias', integerColumns, fromMaybe key (keyColumns definition))
        | otherwise ->
            let integerType = case rest of
                  second : _ -> is "INTEGER" second
                  [] -> False
                primaryKey = integerType && hasPrimaryKey rest
             in ( columns ++ [tokenText first]
                , types ++ [declaredType rest]
                , if primaryKey then Just (length columns) else rowidAlias
                , if integerType then tokenText first : integerColumns else integerColumns
                , if mentionsPrimaryKey rest then [tokenText first] else key
                )
      [] -> (columns, types, rowidAlias, integerColumns, key)

    -- The columns of a PRIMARY KEY (a, b, ...) table constraint, or Nothing for any other.
    keyColumns definition = case definition of
      constraint : _ : more | is "CONSTRAINT" constraint -> keyColumns more
      primaryWord : key : open : more
        | is "PRIMARY" primaryWord && is "KEY" key && is "(" open ->
            either (const Nothing) (Just . fst) (runParser (commaSeparated indexedColumn) (more ++ [Token End ""]))
      _ -> Nothing

    mentionsPrimaryKey tokens = case tokens of
      primaryWord : key : _ | is "PRIMARY" primaryWord && is "KEY" key -> True
      _ : more -> mentionsPrimaryKey more
      [] -> False

    withoutRowidOption tokens = case tokens of
      without : rowid : _ | is "WITHOUT" without && is "ROWID" rowid -> True
      _ : more -> withoutRowidOption more
      [] -> False

    -- PRIMARY KEY, but not PRIMARY KEY DESC, which doesn't make the column the rowid.
    hasPrimaryKey tokens = case tokens of
      primaryWord : key : more
        | is "PRIMARY" primaryWord && is "KEY" key -> not (startsWithDesc more) || hasPrimaryKey (key : more)
      _ : more -> hasPrimaryKey more
      [] -> False

    startsWithDesc (token : _) = is "DESC" token
    startsWithDesc [] = False

-- | The words after a column's name and before its first constraint, like "VARCHAR ( 20 )".
declaredType :: [Token] -> String
declaredType = unwords . map tokenText . takeWhile (\token -> not (any (`is` token) columnConstraints))
  where
    columnConstraints =
      ["CONSTRAINT", "PRIMARY", "NOT", "NULL", "UNIQUE", "CHECK", "DEFAULT", "COLLATE", "REFERENCES", "GENERATED", "AS"]

-- | The tokens of one column or constraint definition, up to the comma or bracket that ends it.
definitionTokens :: Parser [Token]
definitionTokens = go (0 :: Int) []
  where
    go depth definition = do
      token <- peek
      case () of
        _
          | tokenKind token == End -> failNear "CREATE TABLE ended early"
          | depth == 0 && (is "," token || is ")" token) ->
              if null definition then failNear "empty column definition" else pure (reverse definition)
          | otherwise -> do
              advance
              let depth'
                    | is "(" token = depth + 1
                    | is ")" token = depth - 1
                    | otherwise = depth
              go depth' (token : definition)

-- | CREATE [UNIQUE] INDEX [IF NOT EXISTS] name ON table (column [COLLATE x] [ASC|DESC], ...)
createIndex :: Parser CreateIndex
createIndex = do
  expect "CREATE"
  void (accept "UNIQUE")
  expect "INDEX"
  skipIfNotExists
  index <- qualifiedName
  expect "ON"
  table <- name
  expect "("
  columns <- commaSeparated indexedColumn
  expect ")"
  CreateIndex index table columns <$> accept "WHERE"

-- | column [COLLATE x] [ASC|DESC], as in an index or a PRIMARY KEY constraint.
indexedColumn :: Parser String
indexedColumn = do
  column <- name
  collate <- accept "COLLATE"
  when collate (void name)
  ascending <- accept "ASC"
  unless ascending (void (accept "DESC"))
  pure column

skipIfNotExists :: Parser ()
skipIfNotExists = do
  ifWord <- accept "IF"
  when ifWord (expect "NOT" >> expect "EXISTS")

-- | A name, possibly with a schema in front of it, as in main.apples.
qualifiedName :: Parser String
qualifiedName = do
  first <- name
  dotted <- accept "."
  if dotted then name else pure first

peekAll :: Parser [Token]
peekAll = Parser $ \tokens -> Right (tokens, tokens)

peek :: Parser Token
peek = Parser $ \tokens -> Right (case tokens of { token : _ -> token; [] -> Token End "" }, tokens)

advance :: Parser ()
advance = Parser $ \tokens -> Right ((), drop 1 tokens)

accept :: String -> Parser Bool
accept text = do
  token <- peek
  if is text token then advance >> pure True else pure False

expect :: String -> Parser ()
expect text = do
  found <- accept text
  unless found $ failNear ("expected " ++ map toUpper text)

expectNumber :: Parser String
expectNumber = do
  token <- peek
  if tokenKind token == NumberToken then advance >> pure (tokenText token) else failNear "expected a number"

name :: Parser String
name = do
  token <- peek
  if isName token || tokenKind token == StringToken
    then advance >> pure (tokenText token)
    else failNear "expected a name"

optional :: String -> Parser a -> Parser (Maybe a)
optional keyword parser = do
  present <- accept keyword
  if present then Just <$> parser else pure Nothing

commaSeparated :: Parser a -> Parser [a]
commaSeparated item = do
  first <- item
  more <- accept ","
  if more then (first :) <$> commaSeparated item else pure [first]

finish :: Parser ()
finish = do
  void (accept ";")
  token <- peek
  unless (tokenKind token == End) $ failNear "unexpected text"

failNear :: String -> Parser a
failNear message = do
  token <- peek
  let near = if tokenKind token == End then "the end" else "\"" ++ tokenText token ++ "\""
  Parser $ \_ -> Left (message ++ " near " ++ near)
