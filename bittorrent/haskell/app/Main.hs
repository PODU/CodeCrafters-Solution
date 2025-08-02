module Main (main) where

import Bencode
import Control.Exception (Exception (..), Handler (..), SomeException, bracket, catches, throwIO)
import qualified Data.ByteString as B
import Data.ByteString.Builder (Builder, char7, hPutBuilder)
import qualified Data.ByteString.Char8 as BC
import Data.Foldable (for_)
import qualified Data.Map.Strict as Map
import Data.Maybe (fromMaybe)
import Downloader (Downloader (..))
import qualified Downloader
import Failure
import qualified GHC.Foreign as Foreign
import GHC.IO.Encoding (getFileSystemEncoding)
import Json (Json (..))
import qualified Json
import qualified Magnet
import PeerConnection (Connection, Peer)
import qualified PeerConnection
import System.Environment (getArgs)
import System.Exit (ExitCode, exitFailure)
import System.IO
import Text.Read (readMaybe)
import Torrent
import qualified Tracker

-- | Magnet links don't tell us the file size, but trackers want a "left" value, and any non-zero one does.
unknownLength :: Int
unknownLength = 999

main :: IO ()
main = do
  mapM_ (`hSetEncoding` utf8) [stdout, stderr]
  args <- getArgs
  case args of
    command : rest@(_ : _) ->
      run command rest
        `catches` [ Handler (\e -> throwIO (e :: ExitCode))
                  , Handler (\e -> errorExit ("Error: " ++ displayException (e :: SomeException)))
                  ]
    _ -> errorExit "Usage: ./your_program.sh <command> [args...]"

errorExit :: String -> IO a
errorExit message = hPutStrLn stderr message >> exitFailure

run :: String -> [String] -> IO ()
run "decode" (text : _) = do
  value <- orFail . decode =<< argumentBytes text
  printLine (Json.encode (toJson value))
run "info" (path : _) = printLine . describe =<< fromFile path
run "peers" (path : _) = do
  t <- fromFile path
  found <- Tracker.peers (trackerUrl t) (infoHash t) (totalLength t)
  for_ found (putStrLn . Tracker.describe)
run "handshake" (path : peer : _) = do
  t <- fromFile path
  address <- parsePeer peer
  bracket (PeerConnection.open address (infoHash t) False) PeerConnection.close $ \connection ->
    putStrLn ("Peer ID: " ++ hex (PeerConnection.remotePeerId connection))
run "download_piece" (_dashO : output : path : index : _) = do
  downloader <- downloaderFor False =<< fromFile path
  piece <- parseInt index
  Downloader.downloadPiece downloader piece output
run "download" (_dashO : output : path : _) = do
  downloader <- downloaderFor False =<< fromFile path
  Downloader.downloadAll downloader output
run "magnet_parse" (link : _) = do
  magnet <- Magnet.parse =<< argumentBytes link
  B.putStr (BC.pack "Tracker URL: " <> fromMaybe (BC.pack "null") (Magnet.trackerUrl magnet) <> BC.pack "\n")
  putStrLn ("Info Hash: " ++ hex (Magnet.infoHash magnet))
run "magnet_handshake" (link : _) = magnetHandshake =<< Magnet.parse =<< argumentBytes link
run "magnet_info" (link : _) = printLine . describe =<< magnetTorrent =<< Magnet.parse =<< argumentBytes link
run "magnet_download_piece" (_dashO : output : link : index : _) = do
  downloader <- downloaderFor True =<< magnetTorrent =<< Magnet.parse =<< argumentBytes link
  piece <- parseInt index
  Downloader.downloadPiece downloader piece output
run "magnet_download" (_dashO : output : link : _) = do
  downloader <- downloaderFor True =<< magnetTorrent =<< Magnet.parse =<< argumentBytes link
  Downloader.downloadAll downloader output
run command _
  | command `elem` commands = failure ("not enough arguments for " ++ command)
  | otherwise = errorExit ("Unknown command: " ++ command)
  where
    commands =
      [ "decode", "info", "peers", "handshake", "download_piece", "download", "magnet_parse"
      , "magnet_handshake", "magnet_info", "magnet_download_piece", "magnet_download"
      ]

downloaderFor :: Bool -> Torrent -> IO Downloader
downloaderFor extensions t = do
  found <- Tracker.peers (trackerUrl t) (infoHash t) (totalLength t)
  pure Downloader {torrent = t, peers = found, withExtensions = extensions}

magnetTracker :: Magnet.Magnet -> IO B.ByteString
magnetTracker = maybe (failure "magnet link has no tracker (tr=) to ask for peers") pure . Magnet.trackerUrl

magnetHandshake :: Magnet.Magnet -> IO ()
magnetHandshake magnet = do
  tracker <- magnetTracker magnet
  found <- Tracker.peers tracker (Magnet.infoHash magnet) unknownLength
  done <- firstJust found $ \peer -> withPeer peer (Magnet.infoHash magnet) $ \connection -> do
    putStrLn ("Peer ID: " ++ hex (PeerConnection.remotePeerId connection))
    extensionId <- PeerConnection.remoteMetadataExtensionId connection
    for_ extensionId $ \i -> putStrLn ("Peer Metadata Extension ID: " ++ show i)
  maybe (failure "couldn't complete a handshake with any peer") pure done

-- | Turns a magnet link into a full torrent by asking peers for the info dictionary, one peer at a time.
magnetTorrent :: Magnet.Magnet -> IO Torrent
magnetTorrent magnet = do
  tracker <- magnetTracker magnet
  let hash = Magnet.infoHash magnet
  found <- Tracker.peers tracker hash unknownLength
  result <- firstJust found $ \peer -> withPeer peer hash $ \connection -> do
    info <- PeerConnection.fetchMetadata connection hash
    fromInfo tracker info hash
  maybe (failure "no peer would give us the torrent's metadata") pure result

-- | Connects with extensions on, trades extension handshakes, and runs the action.
-- Gives Nothing (and says so) if anything goes wrong, so the caller can try the next peer.
withPeer :: Peer -> B.ByteString -> (Connection -> IO a) -> IO (Maybe a)
withPeer peer hash action = do
  result <- attempt $
    bracket (PeerConnection.open peer hash True) PeerConnection.close $ \connection -> do
      PeerConnection.exchangeExtensionHandshakes connection
      action connection
  case result of
    Right value -> pure (Just value)
    Left message -> do
      hPutStrLn stderr ("Skipping peer " ++ Tracker.describe peer ++ ": " ++ message)
      pure Nothing

firstJust :: [a] -> (a -> IO (Maybe b)) -> IO (Maybe b)
firstJust [] _ = pure Nothing
firstJust (x : xs) f = maybe (firstJust xs f) (pure . Just) =<< f x

-- | "1.2.3.4:6881". The port is split off at the last colon.
parsePeer :: String -> IO Peer
parsePeer text = case break (== ':') (reverse text) of
  (port, _ : host) -> (,) (reverse host) <$> parseInt (reverse port)
  _ -> failure ("peer address has no port: " ++ text)

parseInt :: String -> IO Int
parseInt text = maybe (failure ("For input string: \"" ++ text ++ "\"")) pure (readMaybe text)

-- | The argument's bytes as they came in. GHC decoded them with the file
-- system encoding, which round-trips even bytes that aren't valid text.
argumentBytes :: String -> IO B.ByteString
argumentBytes text = do
  encoding <- getFileSystemEncoding
  Foreign.withCStringLen encoding text B.packCStringLen

printLine :: Builder -> IO ()
printLine builder = hPutBuilder stdout (builder <> char7 '\n')

-- | Swaps bencode's raw types for ones Json prints: byte strings become text,
-- and dictionaries become objects with their keys in byte order.
toJson :: BValue -> Json
toJson (BString bytes) = JString (utf8String bytes)
toJson (BInt n) = JNumber n
toJson (BList items) = JArray (map toJson items)
toJson (BDict entries) = JObject [(utf8String key, toJson value) | (key, value) <- Map.toAscList entries]
