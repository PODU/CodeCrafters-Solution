{-# LANGUAGE OverloadedStrings #-}

-- | The master's side of replication (handshakes, forwarding writes, WAIT),
-- and recording writes to the AOF.
module Redis.Replication
  ( replicationHandlers
  , info
  , recordWrite
  , propagate
  , forgetReplica
  , isGetAck
  ) where

import Control.Monad (forM_, unless, when)
import Data.Bits (shiftL, shiftR, (.&.), (.|.))
import Data.ByteString (ByteString)
import qualified Data.ByteString as BS
import qualified Data.ByteString.Char8 as BC
import Data.IORef
import Data.Int (Int64)
import qualified Data.Map.Strict as M
import Data.Maybe (mapMaybe)
import Data.Word (Word8)
import Redis.Aof (appendAof)
import Redis.Client (clientSend)
import Redis.Database (nowMillis, signal, waitChange)
import Redis.Numbers (intArg, longArg)
import Redis.Resp
import Redis.Types

replicationId :: ByteString
replicationId = "8371b4fb1155b71f4a04d3e1bc3e18c4a990aeeb"

-- | A snapshot of an empty database, sent to every new replica. From real Redis 7.2.
emptySnapshot :: ByteString
emptySnapshot =
  base64Decode
    "UkVESVMwMDEx+glyZWRpcy12ZXIFNy4yLjD6CnJlZGlzLWJpdHPAQPoFY3RpbWXCbQi8ZfoIdXNlZC1tZW3CsMQQAPoIYW9mLWJhc2XAAP/wbjv+wP9aog=="

getAck :: ByteString
getAck = bulkArray ["REPLCONF", "GETACK", "*"]

replicationHandlers :: [(ByteString, Handler)]
replicationHandlers =
  [ ("REPLCONF", replconf)
  , ("PSYNC", psync)
  , ("WAIT", waitForReplicas)
  ]

info :: Env -> IO ByteString
info env = do
  replicas <- readIORef (envReplicas env)
  offset <- readIORef (envOffset env)
  pure $
    BS.concat
      [ "# Replication\r\n"
      , "role:", if envIsReplica env then "slave" else "master", "\r\n"
      , "connected_slaves:", showB (length replicas), "\r\n"
      , "master_replid:", replicationId, "\r\n"
      , "master_repl_offset:", showB offset, "\r\n"
      ]

replconf :: Handler
replconf env c args = do
  sub <- argAt args 1
  if upperB sub == "ACK"
    then do
      -- A replica answering our GETACK. WAIT might be waiting for exactly this.
      n <- longArg =<< argAt args 2
      writeIORef (cAck c) n
      signal env
      pure ""
    else pure ok -- listening-port and capa are only informational

-- | Always a full resync with the (empty) snapshot. The reply is sent right
-- here, under the lock, so no propagated write can overtake it.
psync :: Handler
psync env c _ = do
  modifyIORef' (envReplicas env) (++ [c])
  offset <- readIORef (envOffset env)
  clientSend c $
    BS.concat
      [ simple (BS.concat ["FULLRESYNC ", replicationId, " ", showB offset])
      , "$", showB (BS.length emptySnapshot), "\r\n"
      , emptySnapshot
      ]
  pure ""

-- | Sends a write to every replica and counts it towards our offset.
propagate :: Env -> [ByteString] -> IO ()
propagate env command = do
  replicas <- readIORef (envReplicas env)
  unless (null replicas) $ do
    let encoded = bulkArray command
    forM_ replicas (`clientSend` encoded)
    modifyIORef' (envOffset env) (+ fromIntegral (BS.length encoded))

forgetReplica :: Env -> Client -> IO ()
forgetReplica env c = modifyIORef' (envReplicas env) (filter ((/= cId c) . cId))

-- | Hands a write to the AOF and to any replicas, except while replaying the AOF.
recordWrite :: Env -> [ByteString] -> IO ()
recordWrite env command = do
  replaying <- readIORef (envReplaying env)
  unless replaying $ do
    aof <- readIORef (envAof env)
    forM_ aof (`appendAof` command)
    propagate env command

-- | WAIT numreplicas timeout: how many replicas have everything sent so far?
waitForReplicas :: Handler
waitForReplicas env _ args = do
  wanted <- intArg =<< argAt args 1
  timeoutMillis <- longArg =<< argAt args 2
  offset <- readIORef (envOffset env)
  replicas <- readIORef (envReplicas env)
  if offset == 0 || null replicas
    then pure (integer (length replicas)) -- nothing written yet, so all are up to date
    else do
      let target = offset
      forM_ replicas (`clientSend` getAck)
      modifyIORef' (envOffset env) (+ fromIntegral (BS.length getAck))
      now <- nowMillis
      let deadline = if timeoutMillis == 0 then Nothing else Just (now + timeoutMillis)
          loop = do
            n <- caughtUp env target
            if n >= wanted
              then pure n
              else do
                t <- nowMillis
                case deadline of
                  Just d | d - t <= 0 -> pure n
                  _ -> waitChange env deadline >> loop
      _ <- loop
      integer <$> caughtUp env target

caughtUp :: Env -> Int64 -> IO Int
caughtUp env target = do
  replicas <- readIORef (envReplicas env)
  acks <- mapM (readIORef . cAck) replicas
  pure (length (filter (>= target) acks))

isGetAck :: [ByteString] -> Bool
isGetAck (a : b : _) = upperB a == "REPLCONF" && upperB b == "GETACK"
isGetAck _ = False

base64Decode :: ByteString -> ByteString
base64Decode input = BS.pack (go (mapMaybe value (BS.unpack input)))
  where
    value :: Word8 -> Maybe Int
    value w
      | w >= 65 && w <= 90 = Just (fromIntegral w - 65)
      | w >= 97 && w <= 122 = Just (fromIntegral w - 71)
      | w >= 48 && w <= 57 = Just (fromIntegral w + 4)
      | w == 43 = Just 62
      | w == 47 = Just 63
      | otherwise = Nothing -- padding
    go (a : b : c : d : rest) =
      let n = (a `shiftL` 18) .|. (b `shiftL` 12) .|. (c `shiftL` 6) .|. d
       in byte (n `shiftR` 16) : byte (n `shiftR` 8) : byte n : go rest
    go [a, b, c] =
      let n = (a `shiftL` 18) .|. (b `shiftL` 12) .|. (c `shiftL` 6)
       in [byte (n `shiftR` 16), byte (n `shiftR` 8)]
    go [a, b] = [byte (((a `shiftL` 18) .|. (b `shiftL` 12)) `shiftR` 16)]
    go _ = []
    byte :: Int -> Word8
    byte n = fromIntegral (n .&. 0xFF)
