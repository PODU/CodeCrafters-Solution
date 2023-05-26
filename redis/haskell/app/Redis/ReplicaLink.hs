{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE ScopedTypeVariables #-}

-- | The replica's side: connect to the master, do the handshake, then apply
-- whatever it sends.
module Redis.ReplicaLink (runReplicaLink) where

import Control.Concurrent.MVar (newMVar)
import Control.Exception (SomeException, catch)
import Control.Monad (unless, void)
import Data.Int (Int64)
import Network.Socket
import Network.Socket.ByteString (recv, sendAll)
import Redis.Client (clientSend, newClient)
import Redis.Commands (execute)
import Redis.Database (withLock)
import Redis.Rdb (loadRdb)
import Redis.Replication (isGetAck)
import Redis.Resp
import Redis.Types (Client, Env, showB)
import System.IO (hPutStrLn, stderr)

-- | spec is "host port", as given to --replicaof.
runReplicaLink :: Env -> String -> Int -> IO ()
runReplicaLink env spec ourPort =
  case words spec of
    (host : port : _) -> link host port `catch` \(e :: SomeException) ->
      hPutStrLn stderr ("Lost the connection to the master: " ++ show e)
    _ -> hPutStrLn stderr ("Bad --replicaof value: " ++ spec)
  where
    link host port = do
      addrs <- getAddrInfo (Just defaultHints {addrSocketType = Stream}) (Just host) (Just port)
      addr <- case filter ((== AF_INET) . addrFamily) addrs ++ addrs of
        (a : _) -> pure a
        [] -> ioError (userError "master address not found")
      sock <- socket (addrFamily addr) Stream defaultProtocol
      connect sock (addrAddress addr)
      reader <- newReader (recv sock 65536)
      let send' ws = sendAll sock (bulkArray ws)
      -- Each step waits for the master's answer before moving on.
      send' ["PING"]
      _ <- readLine reader
      send' ["REPLCONF", "listening-port", showB ourPort]
      _ <- readLine reader
      send' ["REPLCONF", "capa", "psync2"]
      _ <- readLine reader
      send' ["PSYNC", "?", "-1"]
      _ <- readLine reader -- +FULLRESYNC <id> <offset>
      snapshot <- readSnapshot reader
      withLock env (loadRdb env snapshot)
      lock <- newMVar ()
      master <- newClient env (Just (lock, sock)) True
      followMaster master reader 0

    -- Apply the master's writes without replying, except to GETACK, which
    -- asks how many bytes we've processed (not counting this GETACK).
    followMaster :: Client -> Reader -> Int64 -> IO ()
    followMaster master reader processed = do
      before <- bytesRead reader
      next <- readCommand reader
      case next of
        Nothing -> pure ()
        Just command -> do
          if isGetAck command
            then clientSend master (bulkArray ["REPLCONF", "ACK", showB processed])
            else unless (null command) $ withLock env (void (execute env master command))
          after <- bytesRead reader
          followMaster master reader (processed + after - before)
