{-# LANGUAGE LambdaCase #-}

-- | Listens for clients and answers their requests. Each connection gets its own
-- thread, and requests on one connection are answered in order.
module Broker (run) where

import Control.Concurrent.MVar (MVar, newMVar)
import Control.Exception (SomeException, displayException, try)
import Data.ByteString (ByteString)
import qualified Data.ByteString as B
import Network.Simple.TCP (HostPreference (HostAny), Socket, recv, send, serve)
import System.IO (hPutStrLn, stderr)

import qualified ApiVersions
import qualified ClusterMetadata
import qualified DescribeTopicPartitions
import qualified Fetch
import qualified Produce
import Request
import qualified WireReader as R
import qualified WireWriter as W

-- | network-simple's serve sets SO_REUSEADDR, so a quick restart doesn't trip over the
-- old socket, and runs each connection in its own thread, closing it afterwards.
run :: Int -> FilePath -> IO ()
run port logDirectory = do
  appendLock <- newMVar ()
  serve HostAny (show port) $ \(socket, _address) -> do
    result <- try (serveConnection appendLock logDirectory socket)
    case result of
      Left err -> hPutStrLn stderr ("Dropping a connection: " ++ displayException (err :: SomeException))
      Right () -> pure ()

serveConnection :: MVar () -> FilePath -> Socket -> IO ()
serveConnection appendLock logDirectory socket = loop
  where
    loop =
      recvExactly socket 4 >>= \case
        -- The client hung up between requests, which is how connections normally end.
        Nothing -> pure ()
        Just sizeBytes -> do
          let size = fromIntegral (R.beInt32At 0 sizeBytes)
          message <- if size < 0 then pure Nothing else recvExactly socket size
          case message of
            Nothing -> hPutStrLn stderr "Dropping a connection: bad or truncated request"
            Just request -> do
              response <- respond appendLock logDirectory request
              case response of
                Left err -> hPutStrLn stderr ("Dropping a connection: " ++ err)
                Right body -> do
                  send socket (W.toStrict (W.int32 (fromIntegral (B.length body)) <> W.bytes body))
                  loop

-- | Exactly the given number of bytes, or Nothing if the client hangs up first.
recvExactly :: Socket -> Int -> IO (Maybe ByteString)
recvExactly socket = go []
  where
    go chunks 0 = pure (Just (B.concat (reverse chunks)))
    go chunks wanted =
      recv socket wanted >>= \case
        Nothing -> pure Nothing
        Just chunk
          | B.null chunk -> pure Nothing
          | otherwise -> go (chunk : chunks) (wanted - B.length chunk)

-- | The response without its size prefix: the response header, then the body.
respond :: MVar () -> FilePath -> ByteString -> IO (Either String ByteString)
respond appendLock logDirectory message =
  case parseRequest message of
    Left err -> pure (Left err)
    Right request
      -- ApiVersions always uses the old response header with no tagged fields, so
      -- that even a client that doesn't know which versions we speak can read it.
      | key == apiVersions -> pure (Right (W.toStrict (W.int32 correlation <> ApiVersions.respond request)))
      | key == apiDescribeTopicPartitions -> withMetadata (pure . DescribeTopicPartitions.respond request)
      | key == apiFetch -> withMetadata (\metadata -> Fetch.respond logDirectory metadata request)
      | key == apiProduce -> withMetadata (\metadata -> Produce.respond appendLock logDirectory metadata request)
      | otherwise -> pure (Left ("unsupported API key " ++ show key))
      where
        key = apiKey request
        correlation = correlationId request
        -- The newer response header: the correlation ID, then (empty) tagged fields.
        withMetadata answer =
          ClusterMetadata.load logDirectory >>= \case
            Left err -> pure (Left err)
            Right metadata ->
              fmap (\body -> W.toStrict (W.int32 correlation <> W.emptyTaggedFields <> body)) <$> answer metadata
