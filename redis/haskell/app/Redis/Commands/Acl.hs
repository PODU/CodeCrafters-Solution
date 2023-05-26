{-# LANGUAGE OverloadedStrings #-}

-- | Users, their passwords, and AUTH. Like Redis, only password hashes are kept.
module Redis.Commands.Acl
  ( aclHandlers
  , passwordlessLogin
  ) where

import Control.Exception (throwIO)
import Control.Monad (when)
import Data.ByteString (ByteString)
import qualified Data.ByteString as BS
import Data.IORef
import Data.List (delete)
import qualified Data.Map.Strict as M
import Data.Maybe (fromMaybe)
import Redis.Resp
import Redis.Sha256 (sha256Hex)
import Redis.Types

aclHandlers :: [(ByteString, Handler)]
aclHandlers =
  [ ("ACL", acl)
  , ("AUTH", auth)
  ]

-- | Whether a brand new connection starts out logged in.
passwordlessLogin :: Env -> IO Bool
passwordlessLogin env = maybe False uNoPass . M.lookup "default" <$> readIORef (envUsers env)

acl :: Handler
acl env c args = do
  sub <- argAt args 1
  case upperB sub of
    "WHOAMI" -> bulk <$> readIORef (cUser c)
    "GETUSER" -> do
      name <- argAt args 2
      describe . M.lookup name <$> readIORef (envUsers env)
    "SETUSER" -> do
      name <- argAt args 2
      users <- readIORef (envUsers env)
      -- Rules before a bad one still apply, like the reference.
      let (user, failure) = applyRules (fromMaybe (User False []) (M.lookup name users)) (drop 3 args)
      modifyIORef' (envUsers env) (M.insert name user)
      maybe (pure ok) cmdError failure
    _ -> cmdError (BS.concat ["ERR unknown subcommand '", sub, "'"])

describe :: Maybe User -> ByteString
describe Nothing = nullBulk
describe (Just user) =
  array
    [ bulk "flags"
    , bulkArray (if uNoPass user then ["nopass"] else [])
    , bulk "passwords"
    , bulkArray (uHashes user)
    ]

applyRules :: User -> [ByteString] -> (User, Maybe ByteString)
applyRules user [] = (user, Nothing)
applyRules user (rule : rest) = case applyRule user rule of
  Left err -> (user, Just err)
  Right user' -> applyRules user' rest

applyRule :: User -> ByteString -> Either ByteString User
applyRule user rule = case BS.uncons rule of
  Just (62, password) -> Right (User False (uHashes user ++ [sha256Hex password])) -- '>'
  Just (60, password) -> Right user {uHashes = delete (sha256Hex password) (uHashes user)} -- '<'
  _ -> case lowerB rule of
    "nopass" -> Right (User True [])
    "resetpass" -> Right (User False [])
    "on" -> Right user
    "off" -> Right user
    _ -> Left (BS.concat ["ERR Error in ACL SETUSER modifier '", rule, "': Syntax error"])

-- | AUTH password, or AUTH username password.
auth :: Handler
auth env c args = do
  when (length args < 2) $ throwIO WrongArgs
  let name = if length args > 2 then args !! 1 else "default"
      password = last args
  users <- readIORef (envUsers env)
  case M.lookup name users of
    Just user | uNoPass user || sha256Hex password `elem` uHashes user -> do
      writeIORef (cAuth c) True
      writeIORef (cUser c) name
      pure ok
    _ -> pure (errorR "WRONGPASS invalid username-password pair or user is disabled.")
