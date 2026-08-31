-- | A small backtracking regex engine. It understands literals, ., \d, \w, \s,
-- [classes], ^ and $, groups with |, the quantifiers * + ? {n} {n,} {n,m},
-- and backreferences like \1. No regex library is used.
--
-- Matching returns the lazy list of every way a piece of the pattern can match,
-- in preference order: greedy quantifiers try more repetitions first and
-- alternatives are tried left to right. Laziness means only as much of that
-- list is computed as it takes to find the first overall match, which is the
-- same backtracking search a hand-written loop would do.
module Regex (Regex, compile, find) where

import Data.Char (digitToInt, isDigit)
import Data.IntMap.Strict (IntMap)
import Data.IntMap.Strict qualified as IntMap
import Data.List (isPrefixOf, tails)
import Data.Maybe (fromMaybe, listToMaybe)

data Node
  = CharTest (Char -> Bool) -- anything that consumes exactly one character
  | StartOfLine
  | EndOfLine
  | Sequence [Node]
  | Alternation [Node]
  | Group Int Node -- a (...) group, which remembers what it matched
  | Backreference Int -- \1, \2 and so on
  | Repeat Node Int (Maybe Int) -- body{min,max}; Nothing means no upper limit

newtype Regex = Regex Node

-- | Where a match attempt has got to: the position, the text left from there,
-- and what each group has captured so far.
data Cursor = Cursor
  { cursorPosition :: !Int
  , cursorRest :: String
  , cursorCaptures :: IntMap String
  }

matchNode :: Node -> Cursor -> [Cursor]
matchNode node cursor@(Cursor position rest captures) = case node of
  CharTest accepts -> case rest of
    c : more | accepts c -> [Cursor (position + 1) more captures]
    _ -> []
  StartOfLine -> [cursor | position == 0]
  EndOfLine -> [cursor | null rest]
  Sequence parts -> foldl (\cursors part -> concatMap (matchNode part) cursors) [cursor] parts
  Alternation options -> concatMap (`matchNode` cursor) options
  Group number body ->
    -- Captures live in the cursor, so a path that fails takes its captures with it.
    [ after {cursorCaptures = IntMap.insert number captured (cursorCaptures after)}
    | after <- matchNode body cursor
    , let captured = take (cursorPosition after - position) rest
    ]
  Backreference number -> case IntMap.lookup number captures of
    Just captured
      | captured `isPrefixOf` rest ->
          let size = length captured
           in [Cursor (position + size) (drop size rest) captures]
    _ -> [] -- not this text, or the group hasn't matched anything yet
  Repeat body low high -> repeatFrom body low high 0 cursor

-- | Greedy: as many repetitions as possible first, then fewer.
repeatFrom :: Node -> Int -> Maybe Int -> Int -> Cursor -> [Cursor]
repeatFrom body low high count cursor = more ++ [cursor | count >= low]
  where
    more
      | maybe True (count <) high =
          [ final
          | after <- matchNode body cursor
          , -- A repetition that matched nothing would loop forever, so it only
            -- counts while we still owe the minimum.
            cursorPosition after /= cursorPosition cursor || count < low
          , final <- repeatFrom body low high (count + 1) after
          ]
      | otherwise = []

-- | The leftmost match that starts at or after the given position, as
-- (start, end). Among matches starting at the same place, the first one the
-- pattern reaches wins.
find :: Regex -> String -> Int -> Maybe (Int, Int)
find (Regex root) text from
  | from > length text = Nothing
  | otherwise =
      listToMaybe
        [ (start, cursorPosition end)
        | (start, suffix) <- zip [from ..] (tails (drop from text))
        , end <- take 1 (matchNode root (Cursor start suffix IntMap.empty))
        ]

data ParserState = ParserState
  { parserInput :: String
  , parserGroups :: Int
  }

-- | A tiny state-and-failure monad, so the parser needs nothing beyond base.
newtype Parser a = Parser {runParser :: ParserState -> Either String (a, ParserState)}

instance Functor Parser where
  fmap f (Parser p) = Parser \s -> case p s of
    Left err -> Left err
    Right (a, s') -> Right (f a, s')

instance Applicative Parser where
  pure a = Parser \s -> Right (a, s)
  Parser pf <*> Parser pa = Parser \s -> case pf s of
    Left err -> Left err
    Right (f, s1) -> case pa s1 of
      Left err -> Left err
      Right (a, s2) -> Right (f a, s2)

instance Monad Parser where
  Parser p >>= k = Parser \s -> case p s of
    Left err -> Left err
    Right (a, s1) -> runParser (k a) s1

failWith :: String -> Parser a
failWith err = Parser \_ -> Left err

getInput :: Parser String
getInput = Parser \s -> Right (parserInput s, s)

setInput :: String -> Parser ()
setInput input = Parser \s -> Right ((), s {parserInput = input})

peek :: Parser (Maybe Char)
peek = listToMaybe <$> getInput

advance :: Parser ()
advance = getInput >>= setInput . drop 1

newGroup :: Parser Int
newGroup = Parser \s -> let n = parserGroups s + 1 in Right (n, s {parserGroups = n})

compile :: String -> Either String Regex
compile source = case runParser parseAlternation (ParserState source 0) of
  Left err -> Left err
  Right (root, state)
    | null (parserInput state) -> Right (Regex root)
    | otherwise -> Left "Unmatched ) or \\)"

-- | a|b|c, up to a closing ) or the end of the pattern.
parseAlternation :: Parser Node
parseAlternation = do
  first <- parseSequence
  options <- go [first]
  pure case options of
    [single] -> single
    _ -> Alternation options
  where
    go acc =
      peek >>= \case
        Just '|' -> do
          advance
          option <- parseSequence
          go (option : acc)
        _ -> pure (reverse acc)

parseSequence :: Parser Node
parseSequence = go []
  where
    go acc =
      peek >>= \case
        Just c | c /= '|' && c /= ')' -> do
          atom <- parseAtom
          piece <- parseQuantifiers atom
          go (piece : acc)
        _ -> pure case reverse acc of
          [single] -> single
          parts -> Sequence parts

parseQuantifiers :: Node -> Parser Node
parseQuantifiers atom =
  peek >>= \case
    Just '*' -> advance >> parseQuantifiers (Repeat atom 0 Nothing)
    Just '+' -> advance >> parseQuantifiers (Repeat atom 1 Nothing)
    Just '?' -> advance >> parseQuantifiers (Repeat atom 0 (Just 1))
    Just '{' ->
      parseBraces >>= \case
        Nothing -> pure atom -- not a real quantifier, so the { stays an ordinary character
        Just (low, high) -> parseQuantifiers (Repeat atom low high)
    _ -> pure atom

-- | {n}, {n,} or {n,m}. Leaves the input alone and returns Nothing if it's none of those.
parseBraces :: Parser (Maybe (Int, Maybe Int))
parseBraces = do
  input <- getInput
  case braces (drop 1 input) of
    Nothing -> pure Nothing
    Just (low, high, rest)
      | maybe False (< low) high -> failWith "Invalid content of \\{\\}"
      | otherwise -> do
          setInput rest
          pure (Just (low, high))
  where
    braces text = case span isDigit text of
      ([], _) -> Nothing
      (digits, rest) ->
        let low = read digits
         in case rest of
              '}' : after -> Just (low, Just low, after)
              ',' : more -> case span isDigit more of
                ([], '}' : after) -> Just (low, Nothing, after) -- {n,} has no upper limit
                (highDigits@(_ : _), '}' : after) -> Just (low, Just (read highDigits), after)
                _ -> Nothing
              _ -> Nothing

parseAtom :: Parser Node
parseAtom =
  getInput >>= \case
    [] -> failWith "Unexpected end of pattern"
    c : _ -> do
      advance
      case c of
        '(' -> do
          number <- newGroup -- numbered by where the ( is, so outer groups come first
          body <- parseAlternation
          peek >>= \case
            Just ')' -> advance >> pure (Group number body)
            _ -> failWith "Unmatched ( or \\("
        '[' -> parseClass
        '.' -> pure (CharTest (/= '\n'))
        '^' -> pure StartOfLine
        '$' -> pure EndOfLine
        '\\' ->
          peek >>= \case
            Nothing -> failWith "Trailing backslash"
            Just escaped -> do
              advance
              pure
                if escaped >= '1' && escaped <= '9'
                  then Backreference (digitToInt escaped)
                  else CharTest (fromMaybe (== escaped) (shorthandClass escaped))
        _ -> pure (CharTest (== c))

-- | [abc], [^abc], [a-z0-9_], and \d or \w inside the brackets.
parseClass :: Parser Node
parseClass = do
  negated <-
    peek >>= \case
      Just '^' -> advance >> pure True
      _ -> pure False
  members <- go True []
  let inClass ch = any ($ ch) members
  pure (CharTest if negated then not . inClass else inClass)
  where
    go :: Bool -> [Char -> Bool] -> Parser [Char -> Bool]
    go first acc =
      getInput >>= \case
        [] -> failWith "Unmatched [, [^, [:, [., or [="
        c : rest
          | c == ']' && not first -> advance >> pure acc -- a ] straight after [ or [^ is just a character
          | otherwise -> case (c, rest) of
              ('\\', escaped : _) -> do
                setInput (drop 1 rest)
                go False (fromMaybe (== escaped) (shorthandClass escaped) : acc)
              (_, '-' : to : after)
                | to /= ']' -> do
                    setInput after
                    go False ((\ch -> ch >= c && ch <= to) : acc)
              _ -> do
                setInput rest
                go False ((== c) : acc)

-- | ASCII only, like grep in the C locale: \w doesn't cover accented letters.
shorthandClass :: Char -> Maybe (Char -> Bool)
shorthandClass = \case
  'd' -> Just isAsciiDigit
  'D' -> Just (not . isAsciiDigit)
  'w' -> Just isWord
  'W' -> Just (not . isWord)
  's' -> Just isSpaceChar
  'S' -> Just (not . isSpaceChar)
  _ -> Nothing
  where
    isAsciiDigit ch = ch >= '0' && ch <= '9'
    isWord ch = ch == '_' || isAsciiDigit ch || (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z')
    -- space, tab, newline, vertical tab, form feed, return
    isSpaceChar ch = ch == ' ' || (ch >= '\t' && ch <= '\r')
