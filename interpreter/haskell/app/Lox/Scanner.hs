-- | Splits source text into tokens. Bad characters are reported and skipped, so
-- scanning always reaches the end.
module Lox.Scanner
  ( scanTokens
  ) where

import Data.Maybe (fromMaybe)
import Data.Ratio ((%))
import Lox.Token

-- | All tokens (ending with EOF) and the error messages, both in source order.
scanTokens :: String -> ([Token], [String])
scanTokens source = go source 1 [] []
  where
    go :: String -> Int -> [Token] -> [String] -> ([Token], [String])
    go [] line toks errs = (reverse (Token EOF "" TNone line : toks), reverse errs)
    go (c : cs) line toks errs =
      case c of
        '(' -> simple LEFT_PAREN
        ')' -> simple RIGHT_PAREN
        '{' -> simple LEFT_BRACE
        '}' -> simple RIGHT_BRACE
        ',' -> simple COMMA
        '.' -> simple DOT
        '-' -> simple MINUS
        '+' -> simple PLUS
        ';' -> simple SEMICOLON
        '*' -> simple STAR
        '!' -> withEqual BANG_EQUAL BANG
        '=' -> withEqual EQUAL_EQUAL EQUAL
        '<' -> withEqual LESS_EQUAL LESS
        '>' -> withEqual GREATER_EQUAL GREATER
        '/' -> case cs of
          ('/' : afterSlashes) -> go (dropWhile (/= '\n') afterSlashes) line toks errs -- comment
          _ -> simple SLASH
        ' ' -> go cs line toks errs
        '\r' -> go cs line toks errs
        '\t' -> go cs line toks errs
        '\n' -> go cs (line + 1) toks errs
        '"' -> scanString
        _
          | isDigitChar c -> scanNumber
          | isAlphaChar c -> scanIdentifier
          | otherwise ->
              go cs line toks (formatLineError line ("Unexpected character: " ++ [c]) : errs)
      where
        simple ty = go cs line (Token ty [c] TNone line : toks) errs

        withEqual two one = case cs of
          ('=' : afterEqual) -> go afterEqual line (Token two [c, '='] TNone line : toks) errs
          _ -> simple one

        -- Strings may span lines; the token gets the line it ends on.
        scanString =
          let (body, afterBody) = break (== '"') cs
              endLine = line + length (filter (== '\n') body)
           in case afterBody of
                ('"' : afterQuote) ->
                  go afterQuote endLine (Token STRING ('"' : body ++ "\"") (TString body) endLine : toks) errs
                _ -> go [] endLine toks (formatLineError endLine "Unterminated string." : errs)

        -- A dot only belongs to the number if a digit follows it, so "123." is 123 then a DOT.
        scanNumber =
          let (intDigits, afterInt) = span isDigitChar (c : cs)
              (text, afterNumber) = case afterInt of
                ('.' : d : more)
                  | isDigitChar d ->
                      let (fracDigits, afterFrac) = span isDigitChar (d : more)
                       in (intDigits ++ "." ++ fracDigits, afterFrac)
                _ -> (intDigits, afterInt)
           in go afterNumber line (Token NUMBER text (TNumber (parseNumber text)) line : toks) errs

        scanIdentifier =
          let (word, afterWord) = span isIdentChar (c : cs)
              ty = fromMaybe IDENTIFIER (lookup word keywords)
           in go afterWord line (Token ty word TNone line : toks) errs

-- | Digits with an optional fraction, converted exactly and then rounded once to a Double.
parseNumber :: String -> Double
parseNumber text =
  let (intPart, rest) = break (== '.') text
      fracPart = drop 1 rest
      mantissa = digitsValue (intPart ++ fracPart)
   in fromRational (mantissa % (10 ^ length fracPart))

digitsValue :: String -> Integer
digitsValue = foldl step 0
  where
    step acc ch = acc * 10 + toInteger (fromEnum ch - fromEnum '0')

keywords :: [(String, TokenType)]
keywords =
  [ ("and", AND), ("class", CLASS), ("else", ELSE), ("false", FALSE)
  , ("for", FOR), ("fun", FUN), ("if", IF), ("nil", NIL)
  , ("or", OR), ("print", PRINT), ("return", RETURN), ("super", SUPER)
  , ("this", THIS), ("true", TRUE), ("var", VAR), ("while", WHILE)
  ]

isDigitChar :: Char -> Bool
isDigitChar ch = ch >= '0' && ch <= '9'

isAlphaChar :: Char -> Bool
isAlphaChar ch = (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || ch == '_'

isIdentChar :: Char -> Bool
isIdentChar ch = isAlphaChar ch || isDigitChar ch
