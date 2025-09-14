-- | Accepts TCP connections and serves HTTP requests on them, one Haskell thread per connection.
module Server (serve) where

import Control.Concurrent (forkIO)
import Control.Exception (IOException, bracket, catch, evaluate, finally, try)
import Control.Monad (forever, void, when)
import Network.Socket
  ( Family (AF_INET)
  , SockAddr (SockAddrInet)
  , Socket
  , SocketOption (ReuseAddr)
  , SocketType (Stream)
  , accept
  , bind
  , close
  , defaultProtocol
  , listen
  , setSocketOption
  , socket
  )
import Request
import Response
import Routes
import System.IO (hFlush, hPutStrLn, stderr, stdout)

-- | How long a kept-alive connection may sit idle before we close it, in microseconds.
idleTimeout :: Int
idleTimeout = 30 * 1000 * 1000

serve :: Routes -> Int -> IO ()
serve routes port = bracket (socket AF_INET Stream defaultProtocol) close $ \sock -> do
  -- The tester restarts the program often. Without SO_REUSEADDR, binding
  -- can fail while the previous run's sockets are still winding down.
  setSocketOption sock ReuseAddr 1
  bind sock (SockAddrInet (fromIntegral port) 0) -- 0 is INADDR_ANY
  listen sock 50
  putStrLn ("Listening on port " ++ show port)
  hFlush stdout
  forever $ do
    (conn, _) <- accept sock
    void (forkIO (handleConnection routes conn))

handleConnection :: Routes -> Socket -> IO ()
handleConnection routes sock =
  (newInput idleTimeout sock >>= serveRequests)
    `catch` idle
    `catch` disconnected
    `finally` close sock
  where
    serveRequests input = do
      next <- try (readRequest input)
      case next of
        Left (BadRequest status _) ->
          writeTo sock True (withHeader "Connection" "close" (response status))
        Right Nothing -> pure () -- the client hung up
        Right (Just request) -> do
          let keepOpen = keepAlive request
          res <- respond request
          writeTo sock (reqMethod request /= "HEAD") (connectionHeader request keepOpen res)
          when keepOpen (serveRequests input)

    respond request = do
      result <- try $ do
        res <- handleRequest routes request
        -- Forced here, so a failure while building the response is caught as a 500.
        evaluate (if hasBody res && acceptsGzip request then gzip res else res)
      case result of
        Right res -> pure res
        Left err -> do
          hPutStrLn stderr ("Error handling " ++ reqMethod request ++ " " ++ reqTarget request ++ ": " ++ show (err :: IOException))
          pure (response 500)

    idle :: IdleTimeout -> IO ()
    idle _ = pure ()

    -- The client went away mid-request or mid-response. Nothing to tell them.
    disconnected :: IOException -> IO ()
    disconnected _ = pure ()

-- | Says whether the connection stays open, when the client needs telling.
connectionHeader :: Request -> Bool -> Response -> Response
connectionHeader request keepOpen
  | not keepOpen = withHeader "Connection" "close"
  | reqVersion request == "HTTP/1.0" = withHeader "Connection" "keep-alive" -- 1.0 clients need to be told it stays open
  | otherwise = id
