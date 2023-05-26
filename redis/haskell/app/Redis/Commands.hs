{-# LANGUAGE MultiWayIf #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE ScopedTypeVariables #-}

-- | Routes each command to its handler, after the checks that apply to all of
-- them: auth, subscribed mode, transactions, and logging writes.
module Redis.Commands
  ( dispatch
  , execute
  , disconnected
  , restorePersistedData
  ) where

import Control.Exception (try)
import Control.Monad (forM_, void, when)
import Data.ByteString (ByteString)
import qualified Data.ByteString as BS
import Data.IORef
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Redis.Aof (openAof)
import Redis.Client
import Redis.Commands.Acl (aclHandlers)
import Redis.Commands.Bitmaps (bitmapHandlers)
import Redis.Commands.Geo (geoHandlers)
import Redis.Commands.Lists (listHandlers)
import Redis.Commands.PubSub (pubSubHandlers, unsubscribeAll)
import Redis.Commands.Server (serverHandlers)
import Redis.Commands.SortedSets (sortedSetHandlers)
import Redis.Commands.Streams (streamHandlers)
import Redis.Commands.Strings (stringHandlers)
import Redis.Config (appendOnly, configGet)
import Redis.Database (version, withLock)
import Redis.Rdb (loadRdbFile)
import Redis.Replication (forgetReplica, recordWrite, replicationHandlers)
import Redis.Resp
import Redis.Sys (joinPath)
import Redis.Types

handlers :: M.Map ByteString Handler
handlers =
  M.fromList $
    concat
      [ serverHandlers
      , stringHandlers
      , bitmapHandlers
      , listHandlers
      , streamHandlers
      , sortedSetHandlers
      , geoHandlers
      , pubSubHandlers
      , aclHandlers
      , replicationHandlers
      ]

-- | These change data, so they get copied to replicas and the AOF.
writes :: S.Set ByteString
writes =
  S.fromList
    ["SET", "DEL", "INCR", "RPUSH", "LPUSH", "LPOP", "XADD", "ZADD", "ZREM", "GEOADD", "SETBIT", "BITOP"]

allowedWhileSubscribed :: S.Set ByteString
allowedWhileSubscribed =
  S.fromList ["SUBSCRIBE", "UNSUBSCRIBE", "PSUBSCRIBE", "PUNSUBSCRIBE", "PING", "QUIT", "RESET"]

-- | Handles one command from a client. The empty string means no reply.
dispatch :: Env -> Client -> [ByteString] -> IO ByteString
dispatch _ _ [] = pure ""
dispatch env c args@(given : _) = do
  let name = upperB given
  authenticated <- readIORef (cAuth c)
  subscribed <- isSubscribed c
  if
    | not authenticated && name /= "AUTH" -> pure (errorR "NOAUTH Authentication required.")
    | subscribed && not (S.member name allowedWhileSubscribed) ->
        pure . errorR $
          BS.concat
            [ "ERR Can't execute '"
            , lowerB given
            , "': only (P|S)SUBSCRIBE / (P|S)UNSUBSCRIBE / PING / QUIT / RESET are allowed in this context"
            ]
    | otherwise -> case name of
        "MULTI" -> do
          queued <- inTransaction c
          if queued
            then pure (errorR "ERR MULTI calls can not be nested")
            else do
              writeIORef (cQueue c) (Just [])
              writeIORef (cRejected c) False
              pure ok
        "EXEC" -> exec env c
        "DISCARD" -> do
          queued <- inTransaction c
          if not queued
            then pure (errorR "ERR DISCARD without MULTI")
            else do
              writeIORef (cQueue c) Nothing
              writeIORef (cWatched c) M.empty
              pure ok
        "WATCH" -> watch env c args
        "UNWATCH" -> do
          writeIORef (cWatched c) M.empty
          pure ok
        _ -> do
          queue <- readIORef (cQueue c)
          case queue of
            Just commands
              | M.member name handlers -> do
                  writeIORef (cQueue c) (Just (args : commands))
                  pure (simple "QUEUED")
              | otherwise -> do
                  -- Redis refuses the whole transaction once a command in it can't even be queued.
                  writeIORef (cRejected c) True
                  pure (errorR (BS.concat ["ERR unknown command '", given, "'"]))
            Nothing -> withLock env (execute env c args)

watch :: Env -> Client -> [ByteString] -> IO ByteString
watch env c args = do
  queued <- inTransaction c
  if
    | queued -> pure (errorR "ERR WATCH inside MULTI is not allowed")
    | length args < 2 -> pure (errorR "ERR wrong number of arguments for 'watch' command")
    | otherwise -> withLock env $ do
        forM_ (drop 1 args) $ \key -> do
          v <- version env key
          modifyIORef' (cWatched c) (M.insert key v)
        pure ok

exec :: Env -> Client -> IO ByteString
exec env c = do
  queue <- readIORef (cQueue c)
  case queue of
    Nothing -> pure (errorR "ERR EXEC without MULTI")
    Just newestFirst -> do
      writeIORef (cQueue c) Nothing
      rejected <- readIORef (cRejected c)
      if rejected
        then do
          writeIORef (cWatched c) M.empty
          pure (errorR "EXECABORT Transaction discarded because of previous errors.")
        else withLock env $ do
          -- Any change to a watched key since WATCH, even setting it back to the
          -- same value, means the transaction was built on stale data.
          watched <- readIORef (cWatched c)
          changed <- mapM (\(key, v) -> (/= v) <$> version env key) (M.toList watched)
          writeIORef (cWatched c) M.empty
          if or changed
            then pure nullArray
            else do
              replies <- mapM (execute env c) (reverse newestFirst)
              pure (array [if BS.null r then nullBulk else r | r <- replies])

-- | Runs a single command. The caller holds the lock.
execute :: Env -> Client -> [ByteString] -> IO ByteString
execute _ _ [] = pure ""
execute env c args@(given : _) = do
  let name = upperB given
  case M.lookup name handlers of
    Nothing -> pure (errorR (BS.concat ["ERR unknown command '", given, "'"]))
    Just handler -> do
      result <- try (handler env c args)
      case result of
        Left (CommandError message) -> pure (errorR message)
        Left WrongArgs ->
          pure (errorR (BS.concat ["ERR wrong number of arguments for '", lowerB name, "' command"]))
        Left NotInteger -> pure (errorR "ERR value is not an integer or out of range")
        Right reply -> do
          when (S.member name writes && not (isError reply)) $ recordWrite env args
          pure reply

disconnected :: Env -> Client -> IO ()
disconnected env c = withLock env $ do
  unsubscribeAll env c
  forgetReplica env c

-- | Loads the AOF when it's switched on, and the RDB snapshot otherwise.
restorePersistedData :: Env -> IO ()
restorePersistedData env
  | appendOnly cfg = do
      replayer <- newClient env Nothing True
      writeIORef (envReplaying env) True
      aof <- openAof cfg (\command -> withLock env (void (execute env replayer command)))
      writeIORef (envReplaying env) False
      writeIORef (envAof env) (Just aof)
  | otherwise =
      withLock env $
        loadRdbFile env (get "dir" `joinPath` get "dbfilename")
  where
    cfg = envConfig env
    get name = maybe "" id (configGet cfg name)
