-- | Runtime values, environments (scopes), and the exceptions used to unwind
-- on runtime errors and return statements.
module Lox.Value
  ( Value (..)
  , LoxFunction (..)
  , LoxClass (..)
  , LoxInstance (..)
  , Env
  , RuntimeError (..)
  , ReturnException (..)
    -- * Environments
  , newEnv
  , define
  , getAt
  , assignAt
  , getVar
  , assignVar
    -- * Classes and functions
  , makeFunction
  , bind
  , findMethod
  , functionArity
  , classArity
    -- * Lox's rules for values
  , isTruthy
  , isEqual
  , stringify
  ) where

import Control.Exception (Exception, throwIO)
import Data.IORef (IORef, modifyIORef', newIORef, readIORef, writeIORef)
import qualified Data.Map.Strict as M
import Lox.Ast (FunDecl (..))
import Lox.Numbers (plain)
import Lox.Token

data Value
  = VNil
  | VBool !Bool
  | VNum !Double
  | VStr String
  | VFun LoxFunction
  | VNative -- the only native function, clock()
  | VClass LoxClass
  | VInstance LoxInstance

-- | fnIdent gives the function an identity for ==: binding a method makes a new
-- function, just like the reference.
data LoxFunction = LoxFunction
  { fnDecl :: FunDecl
  , fnClosure :: Env
  , fnIsInit :: Bool
  , fnIdent :: IORef ()
  }

data LoxClass = LoxClass
  { clsName :: String
  , clsSuper :: Maybe LoxClass
  , clsMethods :: M.Map String LoxFunction
  , clsIdent :: IORef ()
  }

-- | The fields IORef doubles as the instance's identity.
data LoxInstance = LoxInstance
  { instClass :: LoxClass
  , instFields :: IORef (M.Map String Value)
  }

-- | One scope's variables, plus a link to the scope around it.
data Env = Env
  { envValues :: IORef (M.Map String Value)
  , envEnclosing :: Maybe Env
  }

-- | An error while the program runs. The token gives the line for the report.
data RuntimeError = RuntimeError Token String

instance Show RuntimeError where
  show (RuntimeError _ message) = message

instance Exception RuntimeError

-- | Unwinds out of a function body when a return statement runs.
newtype ReturnException = ReturnException Value

instance Show ReturnException where
  show _ = "ReturnException"

instance Exception ReturnException

newEnv :: Maybe Env -> IO Env
newEnv enclosing = do
  ref <- newIORef M.empty
  return (Env ref enclosing)

-- | Redefining is fine. At the top level, var a = 1; var a = 2; is allowed.
define :: Env -> String -> Value -> IO ()
define env name value = modifyIORef' (envValues env) (M.insert name value)

ancestor :: Env -> Int -> Env
ancestor env distance
  | distance <= 0 = env
  | otherwise = case envEnclosing env of
      Just outer -> ancestor outer (distance - 1)
      Nothing -> env

-- | Locals are found by the distance the resolver computed.
getAt :: Env -> Int -> String -> IO Value
getAt env distance name = do
  values <- readIORef (envValues (ancestor env distance))
  return (M.findWithDefault VNil name values)

assignAt :: Env -> Int -> String -> Value -> IO ()
assignAt env distance = define (ancestor env distance)

-- | Looks a name up through the chain of scopes (used for globals).
getVar :: Env -> Token -> IO Value
getVar env tok = do
  values <- readIORef (envValues env)
  case M.lookup (tokLexeme tok) values of
    Just value -> return value
    Nothing -> case envEnclosing env of
      Just outer -> getVar outer tok
      Nothing -> throwIO (undefinedVariable tok)

assignVar :: Env -> Token -> Value -> IO ()
assignVar env tok value = do
  values <- readIORef (envValues env)
  if M.member (tokLexeme tok) values
    then writeIORef (envValues env) (M.insert (tokLexeme tok) value values)
    else case envEnclosing env of
      Just outer -> assignVar outer tok value
      Nothing -> throwIO (undefinedVariable tok)

undefinedVariable :: Token -> RuntimeError
undefinedVariable tok = RuntimeError tok ("Undefined variable '" ++ tokLexeme tok ++ "'.")

makeFunction :: FunDecl -> Env -> Bool -> IO LoxFunction
makeFunction decl closure isInit = do
  ident <- newIORef ()
  return (LoxFunction decl closure isInit ident)

-- | A copy of the method with "this" pointing at the given instance.
bind :: LoxFunction -> LoxInstance -> IO LoxFunction
bind fn inst = do
  env <- newEnv (Just (fnClosure fn))
  define env "this" (VInstance inst)
  ident <- newIORef ()
  return fn {fnClosure = env, fnIdent = ident}

-- | Looks in the class first, then up the chain of superclasses.
findMethod :: LoxClass -> String -> Maybe LoxFunction
findMethod cls name = case M.lookup name (clsMethods cls) of
  Just method -> Just method
  Nothing -> clsSuper cls >>= \super -> findMethod super name

functionArity :: LoxFunction -> Int
functionArity = length . funParams . fnDecl

-- | Arity of init, found through the superclass chain, or 0.
classArity :: LoxClass -> Int
classArity cls = maybe 0 functionArity (findMethod cls "init")

-- | Only false and nil are falsey. Everything else, including 0 and "", is true.
isTruthy :: Value -> Bool
isTruthy VNil = False
isTruthy (VBool b) = b
isTruthy _ = True

-- | Different types are never equal; numbers compare with IEEE == (so -0 == 0
-- and NaN != NaN); functions, classes and instances by identity.
isEqual :: Value -> Value -> Bool
isEqual VNil VNil = True
isEqual (VBool a) (VBool b) = a == b
isEqual (VNum a) (VNum b) = a == b
isEqual (VStr a) (VStr b) = a == b
isEqual (VFun a) (VFun b) = fnIdent a == fnIdent b
isEqual VNative VNative = True
isEqual (VClass a) (VClass b) = clsIdent a == clsIdent b
isEqual (VInstance a) (VInstance b) = instFields a == instFields b
isEqual _ _ = False

stringify :: Value -> String
stringify value = case value of
  VNil -> "nil"
  VBool b -> if b then "true" else "false"
  VNum n -> plain n
  VStr s -> s
  VFun fn -> "<fn " ++ tokLexeme (funName (fnDecl fn)) ++ ">"
  VNative -> "<native fn>"
  VClass cls -> clsName cls
  VInstance inst -> clsName (instClass inst) ++ " instance"
