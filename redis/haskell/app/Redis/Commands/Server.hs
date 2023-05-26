{-# LANGUAGE OverloadedStrings #-}

-- | Commands about the server itself rather than any data.
module Redis.Commands.Server (serverHandlers) where

import Data.ByteString (ByteString)
import qualified Data.ByteString.Char8 as BC
import Redis.Client (isSubscribed)
import Redis.Config (configGet)
import Redis.Replication (info)
import Redis.Resp
import Redis.Types

serverHandlers :: [(ByteString, Handler)]
serverHandlers =
  [ ("PING", ping)
  , ("ECHO", \_ _ args -> bulk <$> argAt args 1)
  , ("CONFIG", config)
  , ("INFO", \env _ _ -> bulk <$> info env)
  , -- redis-cli asks for command docs when it connects. An empty answer keeps it happy.
    ("COMMAND", \_ _ _ -> pure emptyArray)
  ]

ping :: Handler
ping _ c args = do
  subscribed <- isSubscribed c
  let message = case args of
        (_ : m : _) -> Just m
        _ -> Nothing
  pure $
    if subscribed
      then bulkArray ["pong", maybe "" id message]
      else maybe (simple "PONG") bulk message

config :: Handler
config env _ args = do
  sub <- argAt args 1
  if upperB sub /= "GET"
    then cmdError (BC.concat ["ERR CONFIG subcommand '", sub, "' isn't supported"])
    else do
      let found name = case configGet (envConfig env) (BC.unpack name) of
            Just value -> [name, BC.pack value]
            Nothing -> []
      pure (bulkArray (concatMap found (drop 2 args)))
