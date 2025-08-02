-- | One TCP connection to one peer, speaking the BitTorrent peer protocol
-- (BEP 3) and the extension protocol (BEP 10).
--
-- The connection keeps track of choke, unchoke, bitfield and extension
-- handshake messages as they go past, so every read can update it.
module PeerConnection
  ( Peer
  , Connection
  , ourPeerId
  , open
  , close
  , remotePeerId
  , remoteMetadataExtensionId
  , exchangeExtensionHandshakes
  , fetchMetadata
  , downloadPiece
  ) where

import Bencode
import Control.Exception (IOException, onException, try)
import Control.Monad (replicateM, unless, when)
import Data.Bits (shiftL, (.&.), (.|.))
import qualified Data.ByteString as B
import qualified Data.ByteString.Builder as BB
import qualified Data.ByteString.Char8 as BC
import qualified Data.ByteString.Lazy as BL
import Data.IORef
import qualified Data.Map.Strict as Map
import Data.Maybe (isJust)
import Data.Word (Word8)
import Failure
import GHC.IO.Exception (IOException (..))
import Network.Socket (AddrInfo (..), Socket, SocketOption (NoDelay), SocketType (Stream))
import qualified Network.Socket as Socket
import qualified Network.Socket.ByteString as SocketBytes
import System.IO.Unsafe (unsafePerformIO)
import System.Random (randomRIO)
import System.Timeout (timeout)
import Torrent (Dict, dictionary, sha1)

type Peer = (String, Int)

data Connection = Connection
  { connectionSocket :: !Socket
  , remotePeerId :: !B.ByteString
  , remoteSupportsExtensions :: !Bool
  , connectionState :: !(IORef PeerState)
  }

data PeerState = PeerState
  { sawBitfield :: !Bool
  , choked :: !Bool
  , sentInterested :: !Bool
  , metadataExtensionId :: !(Maybe Int)
  }

protocol :: B.ByteString
protocol = BC.pack "BitTorrent protocol"

blockSize, maxPendingRequests :: Int
blockSize = 16 * 1024
maxPendingRequests = 5

connectTimeout, readTimeout :: Int
connectTimeout = 10 * 1000000
-- A peer that goes quiet this long isn't coming back.
readTimeout = 30 * 1000000

-- | The ID we ask peers to use when they send us ut_metadata messages. Any value from 1 to 255 works.
ourMetadataExtensionId :: Int
ourMetadataExtensionId = 16

-- Message IDs from the spec.
choke, unchoke, interested, bitfield, request, piece, extended :: Word8
choke = 0
unchoke = 1
interested = 2
bitfield = 5
request = 6
piece = 7
extended = 20

-- | Our peer ID, picked once per run. Letters and digits only, so it can go
-- into the tracker URL as-is.
ourPeerId :: B.ByteString
ourPeerId = unsafePerformIO $ do
  let alphabet = ['a' .. 'z'] ++ ['0' .. '9']
  suffix <- replicateM 12 ((alphabet !!) <$> randomRIO (0, length alphabet - 1))
  -- A client tag, as the common peer ID convention suggests.
  pure (BC.pack ("-HS0001-" ++ suffix))
{-# NOINLINE ourPeerId #-}

-- | Connects and does the opening handshake. With extensions on, we also say we speak BEP 10.
open :: Peer -> B.ByteString -> Bool -> IO Connection
open (host, port) hash withExtensions = do
  let hints = Socket.defaultHints {addrSocketType = Stream}
  addresses <- try (Socket.getAddrInfo (Just hints) (Just host) (Just (show port)))
  address <- case addresses of
    Right (address : _) -> pure address
    Right [] -> failure "can't connect: no address for that host"
    Left e -> failure ("can't connect: " ++ ioe_description e)
  sock <- Socket.socket (addrFamily address) Stream Socket.defaultProtocol
  ( do
      connected <- try (timeout connectTimeout (Socket.connect sock (addrAddress address)))
      case connected of
        Left e -> failure ("can't connect: " ++ ioe_description e)
        Right Nothing -> failure "can't connect: timeout"
        Right (Just ()) -> pure ()
      Socket.setSocketOption sock NoDelay 1
      handshake sock hash withExtensions
    )
    `onException` Socket.close sock

close :: Connection -> IO ()
close = Socket.close . connectionSocket

handshake :: Socket -> B.ByteString -> Bool -> IO Connection
handshake sock hash withExtensions = do
  -- Bit 20 from the right says "I support the extension protocol".
  let reserved = B.pack (if withExtensions then [0, 0, 0, 0, 0, 0x10, 0, 0] else replicate 8 0)
  send sock (B.singleton (fromIntegral (B.length protocol)) <> protocol <> reserved <> hash <> ourPeerId)

  protocolLength <- B.head <$> readExactly sock 1
  theirProtocol <- readExactly sock (fromIntegral protocolLength)
  theirReserved <- readExactly sock 8
  theirHash <- readExactly sock 20
  peerId <- readExactly sock 20

  when (theirProtocol /= protocol) $ failure "peer didn't answer with a BitTorrent handshake"
  when (theirHash /= hash) $ failure "peer is serving a different torrent"

  state <- newIORef (PeerState False True False Nothing)
  pure
    Connection
      { connectionSocket = sock
      , remotePeerId = peerId
      , remoteSupportsExtensions = B.index theirReserved 5 .&. 0x10 /= 0
      , connectionState = state
      }

-- | The ID the peer wants us to use for ut_metadata, once its extension handshake has arrived.
remoteMetadataExtensionId :: Connection -> IO (Maybe Int)
remoteMetadataExtensionId connection = metadataExtensionId <$> readIORef (connectionState connection)

-- | Waits for the peer's bitfield, then trades extension handshakes if the
-- peer supports them. Afterwards we know which ID it wants for ut_metadata.
exchangeExtensionHandshakes :: Connection -> IO ()
exchangeExtensionHandshakes connection = do
  waitUntil connection sawBitfield
  when (remoteSupportsExtensions connection) $ do
    let handshakeDict = BDict (Map.singleton (BC.pack "m") (BDict (Map.singleton (BC.pack "ut_metadata") (BInt (toInteger ourMetadataExtensionId)))))
    sendMessage connection extended (B.singleton 0 <> encode handshakeDict)
    waitUntil connection (isJust . metadataExtensionId)

-- | Asks for the torrent's info dictionary over ut_metadata (BEP 9), and
-- checks it against the info hash.
fetchMetadata :: Connection -> B.ByteString -> IO Dict
fetchMetadata connection hash = do
  theirId <- remoteMetadataExtensionId connection
  case theirId of
    Nothing -> failure "peer doesn't support the metadata extension"
    Just extensionId -> do
      let requestDict = BDict (Map.fromList [(BC.pack "msg_type", BInt 0), (BC.pack "piece", BInt 0)])
      sendMessage connection extended (B.singleton (fromIntegral extensionId) <> encode requestDict)
      receiveMetadata
  where
    receiveMetadata = do
      (messageId, payload) <- nextMessage connection
      case B.uncons payload of
        Just (target, body) | messageId == extended && fromIntegral target == ourMetadataExtensionId -> do
          -- The payload is a bencoded header, and the metadata itself follows straight after it.
          (header, metadata) <- orFail (decodePrefix body)
          case header of
            BDict entries | Map.lookup (BC.pack "msg_type") entries == Just (BInt 1) -> pure ()
            _ -> failure "peer rejected our metadata request"
          when (sha1 metadata /= hash) $ failure "metadata from peer doesn't match the info hash"
          dictionary =<< orFail (decode metadata)
        _ -> receiveMetadata

-- | Downloads one piece in 16 KiB blocks, keeping a few requests in flight,
-- and checks its hash.
downloadPiece :: Connection -> Int -> Int -> B.ByteString -> IO B.ByteString
downloadPiece connection index size expectedHash = do
  state <- readIORef (connectionState connection)
  unless (sentInterested state) $ do
    sendMessage connection interested B.empty
    modifyIORef' (connectionState connection) (\s -> s {sentInterested = True})
  waitUntil connection (not . choked)

  let blockCount = (size + blockSize - 1) `div` blockSize
  blocks <- fetchBlocks blockCount 0 Map.empty
  -- Blocks are keyed by their offset, so the map has them in order.
  let result = B.concat (Map.elems blocks)
  when (sha1 result /= expectedHash) $ failure ("piece " ++ show index ++ " failed its hash check")
  pure result
  where
    fetchBlocks blockCount requested blocks
      | Map.size blocks >= blockCount = pure blocks
      | otherwise = do
          -- Asking for one block at a time means a round trip per block. A few at once keeps the pipe full.
          requested' <- requestBlocks blockCount requested (Map.size blocks)
          (messageId, payload) <- nextMessage connection
          if messageId == choke
            then failure "peer choked us mid-piece"
            else
              if messageId == piece && B.length payload >= 8 && word32 payload 0 == index
                then fetchBlocks blockCount requested' (Map.insert (word32 payload 4) (B.drop 8 payload) blocks)
                else fetchBlocks blockCount requested' blocks

    requestBlocks blockCount requested received
      | requested < blockCount && requested - received < maxPendingRequests = do
          let begin = requested * blockSize
              len = min blockSize (size - begin)
          sendMessage connection request (bytes (BB.word32BE (fromIntegral index) <> BB.word32BE (fromIntegral begin) <> BB.word32BE (fromIntegral len)))
          requestBlocks blockCount (requested + 1) received
      | otherwise = pure requested

waitUntil :: Connection -> (PeerState -> Bool) -> IO ()
waitUntil connection done = do
  state <- readIORef (connectionState connection)
  unless (done state) $ do
    _ <- nextMessage connection
    waitUntil connection done

-- | Reads the next message, skipping keep-alives, and keeps track of the
-- state messages (choke, unchoke, bitfield, extension handshake) along the way.
nextMessage :: Connection -> IO (Word8, B.ByteString)
nextMessage connection = do
  len <- (`word32` 0) <$> readExactly (connectionSocket connection) 4
  if len == 0
    then nextMessage connection
    else do
      body <- readExactly (connectionSocket connection) len
      let messageId = B.head body
          payload = B.drop 1 body
      modifyIORef' (connectionState connection) (track messageId payload)
      pure (messageId, payload)

track :: Word8 -> B.ByteString -> PeerState -> PeerState
track messageId payload state
  | messageId == choke = state {choked = True}
  | messageId == unchoke = state {choked = False}
  | messageId == bitfield = state {sawBitfield = True}
  | messageId == extended
  , Just (0, dict) <- B.uncons payload
  , Right (BDict entries) <- decode dict
  , Just (BDict m) <- Map.lookup (BC.pack "m") entries
  , Just (BInt extensionId) <- Map.lookup (BC.pack "ut_metadata") m =
      state {metadataExtensionId = Just (fromInteger extensionId)}
  | otherwise = state

sendMessage :: Connection -> Word8 -> B.ByteString -> IO ()
sendMessage connection messageId payload =
  send
    (connectionSocket connection)
    (bytes (BB.word32BE (fromIntegral (B.length payload + 1)) <> BB.word8 messageId) <> payload)

send :: Socket -> B.ByteString -> IO ()
send sock message = do
  result <- try (SocketBytes.sendAll sock message)
  either (failure . describeError) pure result

-- | Reads exactly this many bytes, however TCP splits them up.
readExactly :: Socket -> Int -> IO B.ByteString
readExactly sock total = go total []
  where
    go 0 chunks = pure (B.concat (reverse chunks))
    go remaining chunks = do
      result <- try (timeout readTimeout (SocketBytes.recv sock (min remaining 65536)))
      case result of
        Left e -> failure (describeError e)
        Right Nothing -> failure "peer went quiet"
        Right (Just chunk)
          | B.null chunk -> failure "peer closed the connection"
          | otherwise -> go (remaining - B.length chunk) (chunk : chunks)

describeError :: IOException -> String
describeError = ioe_description

-- | A 4-byte big-endian number at this offset.
word32 :: B.ByteString -> Int -> Int
word32 input at = foldl (\acc i -> acc `shiftL` 8 .|. fromIntegral (B.index input (at + i))) 0 [0 .. 3]

bytes :: BB.Builder -> B.ByteString
bytes = BL.toStrict . BB.toLazyByteString
