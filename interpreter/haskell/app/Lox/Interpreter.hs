-- | Walks the syntax tree and runs it. Runtime errors are thrown as
-- 'RuntimeError' exceptions; return statements unwind as 'ReturnException'.
module Lox.Interpreter
  ( Interp
  , newInterpreter
  , evaluateExpr
  , executeProgram
  ) where

import Control.Exception (throwIO, try)
import Control.Monad (when)
import Data.IORef (modifyIORef', newIORef, readIORef)
import qualified Data.IntMap.Strict as IM
import qualified Data.Map.Strict as M
import Data.Time.Clock.POSIX (getPOSIXTime)
import Lox.Ast
import Lox.Token
import Lox.Value

data Interp = Interp
  { itGlobals :: Env
  , itLocals :: IM.IntMap Int -- node id -> scope depth, from the resolver
  }

newInterpreter :: IM.IntMap Int -> IO Interp
newInterpreter locals = do
  globals <- newEnv Nothing
  define globals "clock" VNative
  return (Interp globals locals)

-- | Evaluates an expression in the global scope (the evaluate command).
evaluateExpr :: Interp -> Expr -> IO Value
evaluateExpr interp = eval interp (itGlobals interp)

executeProgram :: Interp -> [Stmt] -> IO ()
executeProgram interp = mapM_ (exec interp (itGlobals interp))

exec :: Interp -> Env -> Stmt -> IO ()
exec interp env stmt = case stmt of
  Expression expr -> do
    _ <- eval interp env expr
    return ()
  Print expr -> do
    value <- eval interp env expr
    putStrLn (stringify value)
  Var name initializer -> do
    value <- maybe (return VNil) (eval interp env) initializer
    define env (tokLexeme name) value
  Block stmts -> do
    scope <- newEnv (Just env)
    mapM_ (exec interp scope) stmts
  If condition thenBranch elseBranch -> do
    test <- eval interp env condition
    if isTruthy test
      then exec interp env thenBranch
      else maybe (return ()) (exec interp env) elseBranch
  While condition body ->
    let loop = do
          test <- eval interp env condition
          when (isTruthy test) $ do
            exec interp env body
            loop
     in loop
  Function decl -> do
    fn <- makeFunction decl env False
    define env (tokLexeme (funName decl)) (VFun fn)
  Return _ value -> do
    result <- maybe (return VNil) (eval interp env) value
    throwIO (ReturnException result)
  Class name superclass methods -> defineClass interp env name superclass methods

defineClass :: Interp -> Env -> Token -> Maybe (Int, Token) -> [FunDecl] -> IO ()
defineClass interp env name superclass methods = do
  parent <- case superclass of
    Nothing -> return Nothing
    Just (nodeId, superName) -> do
      value <- eval interp env (Variable nodeId superName)
      case value of
        VClass cls -> return (Just cls)
        _ -> throwIO (RuntimeError superName "Superclass must be a class.")

  define env (tokLexeme name) VNil
  -- Matches the extra scope the resolver made, so "super" sits where it expects.
  methodEnv <- case parent of
    Nothing -> return env
    Just cls -> do
      scope <- newEnv (Just env)
      define scope "super" (VClass cls)
      return scope

  functions <- mapM (makeMethod methodEnv) methods
  ident <- newIORef ()
  let cls = LoxClass (tokLexeme name) parent (M.fromList functions) ident
  assignVar env name (VClass cls)
  where
    makeMethod scope method = do
      let methodName = tokLexeme (funName method)
      fn <- makeFunction method scope (methodName == "init")
      return (methodName, fn)

eval :: Interp -> Env -> Expr -> IO Value
eval interp env expr = case expr of
  Literal lit -> return (literalValue lit)
  Grouping inner -> eval interp env inner
  Unary op operand -> do
    value <- eval interp env operand
    case tokType op of
      BANG -> return (VBool (not (isTruthy value)))
      _ -> case value of
        VNum n -> return (VNum (negate n))
        _ -> throwIO (RuntimeError op "Operand must be a number.")
  Binary left op right -> do
    a <- eval interp env left
    b <- eval interp env right
    binaryOp op a b
  Logical left op right -> do
    -- Short-circuits, and hands back the operand itself rather than true or false.
    a <- eval interp env left
    let isOr = tokType op == OR
    if isOr == isTruthy a
      then return a
      else eval interp env right
  Variable nodeId name -> lookUp interp env nodeId name
  Assign nodeId name valueExpr -> do
    value <- eval interp env valueExpr
    case IM.lookup nodeId (itLocals interp) of
      Just depth -> assignAt env depth (tokLexeme name) value
      Nothing -> assignVar (itGlobals interp) name value
    return value
  Call calleeExpr paren argExprs -> do
    callee <- eval interp env calleeExpr
    args <- mapM (eval interp env) argExprs
    callValue interp paren callee args
  Get objectExpr name -> do
    object <- eval interp env objectExpr
    case object of
      VInstance inst -> getProperty inst name
      _ -> throwIO (RuntimeError name "Only instances have properties.")
  Set objectExpr name valueExpr -> do
    -- The object is checked before the value is evaluated.
    object <- eval interp env objectExpr
    case object of
      VInstance inst -> do
        value <- eval interp env valueExpr
        modifyIORef' (instFields inst) (M.insert (tokLexeme name) value)
        return value
      _ -> throwIO (RuntimeError name "Only instances have fields.")
  This nodeId keyword -> lookUp interp env nodeId keyword
  Super nodeId _ method -> do
    let depth = IM.findWithDefault 0 nodeId (itLocals interp)
    superValue <- getAt env depth "super"
    -- "this" always lives one scope inside the scope that holds "super".
    thisValue <- getAt env (depth - 1) "this"
    case (superValue, thisValue) of
      (VClass cls, VInstance inst) -> case findMethod cls (tokLexeme method) of
        Just fn -> VFun <$> bind fn inst
        Nothing -> throwIO (undefinedProperty method)
      _ -> throwIO (undefinedProperty method)

literalValue :: LitValue -> Value
literalValue lit = case lit of
  LNil -> VNil
  LBool b -> VBool b
  LNum n -> VNum n
  LStr s -> VStr s

lookUp :: Interp -> Env -> Int -> Token -> IO Value
lookUp interp env nodeId name = case IM.lookup nodeId (itLocals interp) of
  Just depth -> getAt env depth (tokLexeme name)
  Nothing -> getVar (itGlobals interp) name

binaryOp :: Token -> Value -> Value -> IO Value
binaryOp op left right = case tokType op of
  PLUS -> case (left, right) of
    (VNum a, VNum b) -> return (VNum (a + b))
    (VStr a, VStr b) -> return (VStr (a ++ b))
    _ -> throwIO (RuntimeError op "Operands must be two numbers or two strings.")
  EQUAL_EQUAL -> return (VBool (isEqual left right))
  BANG_EQUAL -> return (VBool (not (isEqual left right)))
  _ -> case (left, right) of
    (VNum a, VNum b) -> return (arithmetic a b)
    _ -> throwIO (RuntimeError op "Operands must be numbers.")
  where
    -- Dividing by zero gives an infinity or NaN, as with any double.
    arithmetic x y = case tokType op of
      MINUS -> VNum (x - y)
      STAR -> VNum (x * y)
      SLASH -> VNum (x / y)
      GREATER -> VBool (x > y)
      GREATER_EQUAL -> VBool (x >= y)
      LESS -> VBool (x < y)
      LESS_EQUAL -> VBool (x <= y)
      _ -> VNil

-- | Fields win over methods, so a field can shadow a method of the same name.
getProperty :: LoxInstance -> Token -> IO Value
getProperty inst name = do
  fields <- readIORef (instFields inst)
  case M.lookup (tokLexeme name) fields of
    Just value -> return value
    Nothing -> case findMethod (instClass inst) (tokLexeme name) of
      Just method -> VFun <$> bind method inst
      Nothing -> throwIO (undefinedProperty name)

undefinedProperty :: Token -> RuntimeError
undefinedProperty name = RuntimeError name ("Undefined property '" ++ tokLexeme name ++ "'.")

callValue :: Interp -> Token -> Value -> [Value] -> IO Value
callValue interp paren callee args = case callee of
  VFun fn -> do
    checkArity (functionArity fn)
    callFunction interp fn args
  VClass cls -> do
    checkArity (classArity cls)
    instantiate interp cls args
  VNative -> do
    checkArity 0
    seconds <- getPOSIXTime
    return (VNum (realToFrac seconds))
  _ -> throwIO (RuntimeError paren "Can only call functions and classes.")
  where
    argCount = length args
    checkArity arity =
      when (argCount /= arity) $
        throwIO
          ( RuntimeError
              paren
              ("Expected " ++ show arity ++ " arguments but got " ++ show argCount ++ ".")
          )

callFunction :: Interp -> LoxFunction -> [Value] -> IO Value
callFunction interp fn args = do
  scope <- newEnv (Just (fnClosure fn))
  mapM_ (\(param, arg) -> define scope (tokLexeme param) arg) (zip (funParams (fnDecl fn)) args)
  outcome <- try (mapM_ (exec interp scope) (funBody (fnDecl fn)))
  case outcome of
    Left (ReturnException value) -> finish value
    Right () -> finish VNil
  where
    -- init always hands back the instance, even after a bare "return;".
    finish value
      | fnIsInit fn = getAt (fnClosure fn) 0 "this"
      | otherwise = return value

-- | Calling a class makes an instance and runs init, if there is one, with the arguments.
instantiate :: Interp -> LoxClass -> [Value] -> IO Value
instantiate interp cls args = do
  fields <- newIORef M.empty
  let inst = LoxInstance cls fields
  case findMethod cls "init" of
    Nothing -> return ()
    Just initializer -> do
      bound <- bind initializer inst
      _ <- callFunction interp bound args
      return ()
  return (VInstance inst)
