-- | Prints an expression in Lisp style, like (* (- 1.0) (group 2.0)), for the parse command.
module Lox.AstPrinter
  ( printExpr
  ) where

import Lox.Ast
import Lox.Numbers (literal)
import Lox.Token

printExpr :: Expr -> String
printExpr expr = case expr of
  Binary left op right -> wrap (tokLexeme op) [left, right]
  Logical left op right -> wrap (tokLexeme op) [left, right]
  Grouping inner -> wrap "group" [inner]
  Unary op right -> wrap (tokLexeme op) [right]
  Literal value -> case value of
    LNil -> "nil"
    LBool b -> if b then "true" else "false"
    LNum n -> literal n
    LStr s -> s
  Variable _ name -> tokLexeme name
  Assign _ name value -> wrap ("= " ++ tokLexeme name) [value]
  Call callee _ args -> "(call " ++ printExpr callee ++ concatMap ((' ' :) . printExpr) args ++ ")"
  Get object name -> "(. " ++ printExpr object ++ " " ++ tokLexeme name ++ ")"
  Set object name value ->
    "(= " ++ printExpr object ++ " " ++ tokLexeme name ++ " " ++ printExpr value ++ ")"
  This _ _ -> "this"
  Super _ _ method -> "(super " ++ tokLexeme method ++ ")"

wrap :: String -> [Expr] -> String
wrap name parts = "(" ++ name ++ concatMap ((' ' :) . printExpr) parts ++ ")"
