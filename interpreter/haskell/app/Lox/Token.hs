-- | Tokens, plus the two compile-time error message formats the tests expect.
module Lox.Token
  ( TokenType (..)
  , TokLiteral (..)
  , Token (..)
  , formatTokenError
  , formatLineError
  ) where

-- | Constructor names double as the names printed by the tokenize command (via 'show').
data TokenType
  -- Punctuation
  = LEFT_PAREN | RIGHT_PAREN | LEFT_BRACE | RIGHT_BRACE
  | COMMA | DOT | MINUS | PLUS | SEMICOLON | SLASH | STAR
  -- Operators that might be one or two characters
  | BANG | BANG_EQUAL
  | EQUAL | EQUAL_EQUAL
  | GREATER | GREATER_EQUAL
  | LESS | LESS_EQUAL
  -- Literals
  | IDENTIFIER | STRING | NUMBER
  -- Keywords
  | AND | CLASS | ELSE | FALSE | FUN | FOR | IF | NIL | OR
  | PRINT | RETURN | SUPER | THIS | TRUE | VAR | WHILE
  | EOF
  deriving (Eq, Show)

-- | The value carried by number and string tokens; 'TNone' for everything else.
data TokLiteral
  = TNone
  | TString String
  | TNumber Double
  deriving (Show)

data Token = Token
  { tokType :: !TokenType
  , tokLexeme :: String
  , tokLiteral :: TokLiteral
  , tokLine :: !Int
  }
  deriving (Show)

-- | "[line N] Error at 'x': message", or "at end" for the EOF token.
formatTokenError :: Token -> String -> String
formatTokenError tok message
  | tokType tok == EOF = prefix ++ " at end: " ++ message
  | otherwise = prefix ++ " at '" ++ tokLexeme tok ++ "': " ++ message
  where
    prefix = "[line " ++ show (tokLine tok) ++ "] Error"

-- | "[line N] Error: message", used by the scanner.
formatLineError :: Int -> String -> String
formatLineError line message = "[line " ++ show line ++ "] Error: " ++ message
