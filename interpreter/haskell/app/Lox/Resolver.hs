-- | Runs once over the program before it executes. It works out, for every
-- local variable use, how many scopes out its declaration lives (keyed by the
-- node's unique id), so a closure keeps seeing the variable it closed over. It
-- also reports static errors like returning from top-level code.
module Lox.Resolver
  ( resolveProgram
  ) where

import Control.Monad (forM_, when)
import Control.Monad.State.Strict (State, execState, gets, modify')
import qualified Data.IntMap.Strict as IM
import Data.List (findIndex)
import qualified Data.Map.Strict as M
import Lox.Ast
import Lox.Token

data FunctionKind = FNone | FFunction | FMethod | FInitializer
  deriving (Eq)

data ClassKind = CNone | CClass | CSubclass
  deriving (Eq)

data RState = RState
  { rsScopes :: [M.Map String Bool] -- innermost first; name -> initializer finished?
  , rsFunction :: FunctionKind
  , rsClass :: ClassKind
  , rsLocals :: IM.IntMap Int
  , rsErrors :: [String] -- newest first
  }

type Resolve = State RState

-- | The scope depth of every resolved local (globals are absent) and the
-- static errors in the order they were found.
resolveProgram :: [Stmt] -> (IM.IntMap Int, [String])
resolveProgram stmts =
  let final = execState (mapM_ resolveStmt stmts) (RState [] FNone CNone IM.empty [])
   in (rsLocals final, reverse (rsErrors final))

reportError :: Token -> String -> Resolve ()
reportError tok message =
  modify' (\s -> s {rsErrors = formatTokenError tok message : rsErrors s})

resolveStmt :: Stmt -> Resolve ()
resolveStmt stmt = case stmt of
  Block stmts -> do
    beginScope
    mapM_ resolveStmt stmts
    endScope
  Var name initializer -> do
    declare name
    mapM_ resolveExpr initializer
    define name
  Function decl -> do
    -- Defined before the body is resolved, so a function can call itself.
    declare (funName decl)
    define (funName decl)
    resolveFunction decl FFunction
  Class name superclass methods -> resolveClass name superclass methods
  Expression expr -> resolveExpr expr
  If condition thenBranch elseBranch -> do
    resolveExpr condition
    resolveStmt thenBranch
    mapM_ resolveStmt elseBranch
  Print expr -> resolveExpr expr
  Return keyword value -> do
    kind <- gets rsFunction
    when (kind == FNone) $
      reportError keyword "Can't return from top-level code."
    case value of
      Nothing -> return ()
      Just expr -> do
        when (kind == FInitializer) $
          reportError keyword "Can't return a value from an initializer."
        resolveExpr expr
  While condition body -> do
    resolveExpr condition
    resolveStmt body

resolveClass :: Token -> Maybe (Int, Token) -> [FunDecl] -> Resolve ()
resolveClass name superclass methods = do
  enclosingClass <- gets rsClass
  setClass CClass
  declare name
  define name

  case superclass of
    Nothing -> return ()
    Just (nodeId, superName) -> do
      when (tokLexeme name == tokLexeme superName) $
        reportError superName "A class can't inherit from itself."
      setClass CSubclass
      resolveExpr (Variable nodeId superName)
      -- Methods of a subclass sit inside an extra scope that holds "super".
      beginScope
      defineName "super"

  beginScope
  defineName "this"
  forM_ methods $ \method ->
    resolveFunction method (if tokLexeme (funName method) == "init" then FInitializer else FMethod)
  endScope

  case superclass of
    Nothing -> return ()
    Just _ -> endScope
  setClass enclosingClass
  where
    setClass :: ClassKind -> Resolve ()
    setClass kind = modify' (\s -> s {rsClass = kind})

resolveFunction :: FunDecl -> FunctionKind -> Resolve ()
resolveFunction decl kind = do
  enclosingFunction <- gets rsFunction
  setFunction kind
  beginScope
  forM_ (funParams decl) $ \param -> do
    declare param
    define param
  mapM_ resolveStmt (funBody decl)
  endScope
  setFunction enclosingFunction
  where
    setFunction :: FunctionKind -> Resolve ()
    setFunction k = modify' (\s -> s {rsFunction = k})

resolveExpr :: Expr -> Resolve ()
resolveExpr expr = case expr of
  Variable nodeId name -> do
    scopes <- gets rsScopes
    case scopes of
      (innermost : _)
        | M.lookup (tokLexeme name) innermost == Just False ->
            reportError name "Can't read local variable in its own initializer."
      _ -> return ()
    resolveLocal nodeId name
  Assign nodeId name value -> do
    resolveExpr value
    resolveLocal nodeId name
  Binary left _ right -> resolveExpr left >> resolveExpr right
  Logical left _ right -> resolveExpr left >> resolveExpr right
  Call callee _ args -> do
    resolveExpr callee
    mapM_ resolveExpr args
  Get object _ -> resolveExpr object
  Set object _ value -> do
    resolveExpr value
    resolveExpr object
  Grouping inner -> resolveExpr inner
  Unary _ right -> resolveExpr right
  Literal _ -> return ()
  This nodeId keyword -> do
    kind <- gets rsClass
    if kind == CNone
      then reportError keyword "Can't use 'this' outside of a class."
      else resolveLocal nodeId keyword
  Super nodeId keyword _ -> do
    kind <- gets rsClass
    case kind of
      CNone -> reportError keyword "Can't use 'super' outside of a class."
      CClass -> reportError keyword "Can't use 'super' in a class with no superclass."
      CSubclass -> resolveLocal nodeId keyword

-- | Records how many scopes out the name lives. Not found means it's a global.
resolveLocal :: Int -> Token -> Resolve ()
resolveLocal nodeId name = do
  scopes <- gets rsScopes
  case findIndex (M.member (tokLexeme name)) scopes of
    Just depth -> modify' (\s -> s {rsLocals = IM.insert nodeId depth (rsLocals s)})
    Nothing -> return ()

beginScope :: Resolve ()
beginScope = modify' (\s -> s {rsScopes = M.empty : rsScopes s})

endScope :: Resolve ()
endScope = modify' (\s -> s {rsScopes = drop 1 (rsScopes s)})

-- | Declared but not ready yet, so its own initializer can't read it.
declare :: Token -> Resolve ()
declare name = do
  scopes <- gets rsScopes
  case scopes of
    [] -> return ()
    (innermost : outer) -> do
      when (M.member (tokLexeme name) innermost) $
        reportError name "Already a variable with this name in this scope."
      modify' (\s -> s {rsScopes = M.insert (tokLexeme name) False innermost : outer})

define :: Token -> Resolve ()
define = defineName . tokLexeme

defineName :: String -> Resolve ()
defineName name = modify' $ \s -> case rsScopes s of
  (innermost : outer) -> s {rsScopes = M.insert name True innermost : outer}
  [] -> s
