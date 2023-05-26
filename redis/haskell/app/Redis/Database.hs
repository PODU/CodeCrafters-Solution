{-# LANGUAGE OverloadedStrings #-}

-- | The keyspace: values, lazy expiry, the versions behind WATCH, the global
-- lock, and the change signal that blocking commands wait on.
module Redis.Database
  ( nowMillis
  , withLock
  , signal
  , waitChange
  , dbGet
  , getString
  , getList
  , getZSet
  , getStream
  , dbPut
  , dbExpireAt
  , dbRemove
  , touch
  , version
  , dbKeys
  , typeOf
  ) where

import Control.Concurrent.MVar (putMVar, takeMVar)
import Control.Concurrent.STM
import Control.Exception (bracket_)
import Control.Monad (filterM, unless, when)
import Data.ByteString (ByteString)
import Data.IORef
import Data.Int (Int64)
import qualified Data.Map.Strict as M
import Data.Maybe (isJust)
import Data.Sequence (Seq)
import Data.Time.Clock.POSIX (getPOSIXTime)
import Redis.Types

nowMillis :: IO Int64
nowMillis = do
  t <- getPOSIXTime
  pure (floor (t * 1000))

-- | Runs a command with the one global lock held, as real Redis runs one at a time.
withLock :: Env -> IO a -> IO a
withLock env = bracket_ (takeMVar (envLock env)) (putMVar (envLock env) ())

signal :: Env -> IO ()
signal env = atomically (modifyTVar' (envSignal env) (+ 1))

-- | Called with the lock held: lets go of it until something changes or the
-- deadline (in epoch milliseconds) passes, then takes it back.
waitChange :: Env -> Maybe Int64 -> IO ()
waitChange env deadline = do
  seen <- readTVarIO (envSignal env)
  putMVar (envLock env) ()
  timer <- case deadline of
    Nothing -> pure Nothing
    Just d -> do
      now <- nowMillis
      Just <$> registerDelay (fromIntegral (max 0 (d - now)) * 1000)
  atomically $ do
    current <- readTVar (envSignal env)
    timedOut <- maybe (pure False) readTVar timer
    unless (current /= seen || timedOut) retry
  takeMVar (envLock env)

-- | The value, or Nothing if the key is missing or has expired.
dbGet :: Env -> ByteString -> IO (Maybe Value)
dbGet env key = do
  expires <- readIORef (envExpires env)
  case M.lookup key expires of
    Just deadline -> do
      now <- nowMillis
      when (deadline <= now) $ do
        modifyIORef' (envValues env) (M.delete key)
        modifyIORef' (envExpires env) (M.delete key)
    Nothing -> pure ()
  M.lookup key <$> readIORef (envValues env)

getString :: Env -> ByteString -> IO (Maybe ByteString)
getString env key = dbGet env key >>= f
  where
    f Nothing = pure Nothing
    f (Just (VString s)) = pure (Just s)
    f (Just _) = wrongType

getList :: Env -> ByteString -> IO (Maybe (Seq ByteString))
getList env key = dbGet env key >>= f
  where
    f Nothing = pure Nothing
    f (Just (VList l)) = pure (Just l)
    f (Just _) = wrongType

getZSet :: Env -> ByteString -> IO (Maybe ZSet)
getZSet env key = dbGet env key >>= f
  where
    f Nothing = pure Nothing
    f (Just (VZSet z)) = pure (Just z)
    f (Just _) = wrongType

getStream :: Env -> ByteString -> IO (Maybe Stream)
getStream env key = dbGet env key >>= f
  where
    f Nothing = pure Nothing
    f (Just (VStream s)) = pure (Just s)
    f (Just _) = wrongType

-- | Stores a value and leaves any expiry alone. SET clears it separately.
dbPut :: Env -> ByteString -> Value -> IO ()
dbPut env key value = do
  modifyIORef' (envValues env) (M.insert key value)
  touch env key

dbExpireAt :: Env -> ByteString -> Maybe Int64 -> IO ()
dbExpireAt env key Nothing = modifyIORef' (envExpires env) (M.delete key)
dbExpireAt env key (Just d) = modifyIORef' (envExpires env) (M.insert key d)

dbRemove :: Env -> ByteString -> IO Bool
dbRemove env key = do
  existed <- isJust <$> dbGet env key
  modifyIORef' (envValues env) (M.delete key)
  modifyIORef' (envExpires env) (M.delete key)
  when existed (touch env key)
  pure existed

-- | Bumps the key's version (for WATCH) and wakes anything blocked.
touch :: Env -> ByteString -> IO ()
touch env key = do
  modifyIORef' (envVersions env) (M.insertWith (+) key 1)
  signal env

version :: Env -> ByteString -> IO Int
version env key = M.findWithDefault 0 key <$> readIORef (envVersions env)

dbKeys :: Env -> IO [ByteString]
dbKeys env = do
  keys <- M.keys <$> readIORef (envValues env)
  filterM (fmap isJust . dbGet env) keys

typeOf :: Env -> ByteString -> IO ByteString
typeOf env key = do
  v <- dbGet env key
  pure $ case v of
    Nothing -> "none"
    Just (VString _) -> "string"
    Just (VList _) -> "list"
    Just (VZSet _) -> "zset"
    Just (VStream _) -> "stream"
