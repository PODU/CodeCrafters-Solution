-- | Syntax tree nodes. Variable, Assign, This and Super carry a unique id from the
-- parser; the resolver's scope-depth map is keyed by it (node identity, not
-- structural equality).
module Lox.Ast
  ( LitValue (..)
  , Expr (..)
  , Stmt (..)
  , FunDecl (..)
  ) where

import Lox.Token (Token)

data LitValue
  = LNil
  | LBool Bool
  | LNum Double
  | LStr String

data Expr
  = Assign !Int Token Expr -- id, name, value
  | Binary Expr Token Expr
  | Call Expr Token [Expr] -- callee, closing paren, arguments
  | Get Expr Token
  | Grouping Expr
  | Literal LitValue
  | Logical Expr Token Expr
  | Set Expr Token Expr -- object, name, value
  | Super !Int Token Token -- id, keyword, method
  | This !Int Token
  | Unary Token Expr
  | Variable !Int Token

data Stmt
  = Block [Stmt]
  | Class Token (Maybe (Int, Token)) [FunDecl] -- superclass: the id and name of its Variable node
  | Expression Expr
  | Function FunDecl
  | If Expr Stmt (Maybe Stmt)
  | Print Expr
  | Return Token (Maybe Expr)
  | Var Token (Maybe Expr)
  | While Expr Stmt

data FunDecl = FunDecl
  { funName :: Token
  , funParams :: [Token]
  , funBody :: [Stmt]
  }
