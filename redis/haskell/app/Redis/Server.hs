{-# LANGUAGE ScopedTypeVariables #-}

-- | Accepts connections and gives each one its own thread.
module Redis.Server (runServer) where

import Control.Concurrent (forkIO)
import Control.Concurrent.MVar (newMVar)
import Control.Exception (SomeException, catch, finally, try)
import Control.Monad (forM_, forever, unless, void)
import qualified Data.ByteString as BS
import Network.Socket
import Network.Socket.ByteString (recv)
import Redis.Client (clientSend, newClient)
import Redis.Commands (disconnected, dispatch)
import Redis.Commands.Acl (passwordlessLogin)
import Redis.Config (configGet, configPort)
import Redis.ReplicaLink (runReplicaLink)
import Redis.Resp (newReader, readCommand)
import Redis.Types (Env (..))

runServer :: Env -> IO ()
runServer env = do
  let port = configPort (envConfig env)
  listener <- socket AF_INET Stream defaultProtocol
  -- The tester restarts us constantly, and this stops "address already in use".
  setSocketOption listener ReuseAddr 1
  bind listener (SockAddrInet (fromIntegral port) (tupleToHostAddress (0, 0, 0, 0)))
  listen listener 128
  putStrLn ("Listening on port " ++ show port)

  -- Only connect to a master once we're listening.
  forM_ (configGet (envConfig env) "replicaof") $ \spec ->
    void (forkIO (runReplicaLink env spec port))

  forever $ do
    (conn, _) <- accept listener
    void (forkIO (serve env conn))

serve :: Env -> Socket -> IO ()
serve env conn = do
  _ <- try (setSocketOption conn NoDelay 1) :: IO (Either SomeException ())
  lock <- newMVar ()
  authenticated <- passwordlessLogin env
  client <- newClient env (Just (lock, conn)) authenticated
  reader <- newReader (recv conn 65536)
  let loop = do
        next <- readCommand reader
        case next of
          Nothing -> pure ()
          Just [] -> loop
          Just command -> do
            reply <- dispatch env client command
            unless (BS.null reply) (clientSend client reply)
            loop
  -- A client vanishing mid-command is routine. Just let it go.
  (loop `catch` \(_ :: SomeException) -> pure ())
    `finally` (disconnected env client >> close conn)
