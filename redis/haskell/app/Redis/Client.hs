{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE ScopedTypeVariables #-}

-- | Creating connection state and writing to a connection.
module Redis.Client
  ( newClient
  , clientSend
  , inTransaction
  , isSubscribed
  ) where

import Control.Concurrent.MVar (MVar, withMVar)
import Control.Exception (SomeException, catch)
import Data.ByteString (ByteString)
import Data.IORef
import Data.Maybe (isJust)
import qualified Data.Map.Strict as M
import Network.Socket (Socket)
import Network.Socket.ByteString (sendAll)
import Redis.Types

newClient :: Env -> Maybe (MVar (), Socket) -> Bool -> IO Client
newClient env conn authenticated = do
  i <- newId env
  Client i conn
    <$> newIORef authenticated
    <*> newIORef "default"
    <*> newIORef Nothing
    <*> newIORef False
    <*> newIORef M.empty
    <*> newIORef []
    <*> newIORef 0

-- | Other connections write here too (PUBLISH, propagation to replicas), so
-- every write takes the connection's own lock. Errors are left for the
-- reading side to notice.
clientSend :: Client -> ByteString -> IO ()
clientSend c bytes = case cConn c of
  Nothing -> pure ()
  Just (lock, sock) ->
    withMVar lock (\_ -> sendAll sock bytes) `catch` \(_ :: SomeException) -> pure ()

inTransaction :: Client -> IO Bool
inTransaction c = isJust <$> readIORef (cQueue c)

isSubscribed :: Client -> IO Bool
isSubscribed c = not . null <$> readIORef (cChannels c)
