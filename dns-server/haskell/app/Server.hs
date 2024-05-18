-- | Listens for DNS queries over UDP and answers each one on its own Haskell thread.
module Server (serve) where

import Control.Concurrent (forkIO)
import Control.Concurrent.MVar (newEmptyMVar, putMVar, takeMVar)
import Control.Exception (IOException, SomeException, bracket, handle, try)
import Control.Monad (forM, forever, void)
import Data.Bits (shiftL, (.|.))
import Data.ByteString (ByteString)
import qualified Data.ByteString as BS
import Data.Foldable (traverse_)
import Data.Word (Word16)
import Forwarder (Forwarder, resolve)
import Message
import Network.Socket
  ( Family (AF_INET)
  , SockAddr (SockAddrInet)
  , Socket
  , SocketType (Datagram)
  , bind
  , close
  , defaultProtocol
  , socket
  )
import Network.Socket.ByteString (recvFrom, sendAllTo)
import System.IO (hFlush, hPutStrLn, stderr, stdout)
import System.IO.Error (ioeGetErrorString, isUserError)

-- | Handed out when there's no upstream server, or it had nothing for us.
placeholder :: Question -> ResourceRecord
placeholder question = ResourceRecord (qName question) typeA classIn 60 (BS.pack [8, 8, 8, 8])

notImplemented, formatError :: Int
notImplemented = 4
formatError = 1

-- | Nothing means answer everything ourselves.
serve :: Maybe Forwarder -> Int -> IO ()
serve forwarder port = bracket (socket AF_INET Datagram defaultProtocol) close $ \sock -> do
  bind sock (SockAddrInet (fromIntegral port) 0) -- 0 is INADDR_ANY
  putStrLn ("Listening on UDP port " ++ show port)
  hFlush stdout
  forever $ do
    (request, client) <- recvFrom sock 4096
    -- Forwarding can take a while, so don't make other clients wait behind it.
    void (forkIO (respond forwarder sock request client))

respond :: Maybe Forwarder -> Socket -> ByteString -> SockAddr -> IO ()
respond forwarder sock request client = handle couldNotAnswer $ do
  outgoing <- answer forwarder request
  traverse_ (\bytes -> sendAllTo sock bytes client) outgoing
  where
    couldNotAnswer :: IOException -> IO ()
    couldNotAnswer err = hPutStrLn stderr ("Couldn't answer " ++ show client ++ ": " ++ describe err)

    describe err
      | isUserError err = ioeGetErrorString err
      | otherwise = show err

-- | Builds the reply to one request, or Nothing when it's too broken to reply to.
answer :: Maybe Forwarder -> ByteString -> IO (Maybe ByteString)
answer forwarder request = case parse request of
  Left _
    -- We can still say "format error", as long as there's an ID to reply to.
    | BS.length request < 2 -> pure Nothing
    | otherwise -> Just <$> reply requestId 0 False formatError [] []
  Right query -> answerQuery forwarder (msgHeader query) (msgQuestions query)
  where
    requestId = fromIntegral (BS.index request 0) `shiftL` 8 .|. fromIntegral (BS.index request 1)

answerQuery :: Maybe Forwarder -> Header -> [Question] -> IO (Maybe ByteString)
answerQuery forwarder header questions
  | hResponse header = pure Nothing -- someone sent us a reply; answering it could start an endless back-and-forth
  | hOpcode header /= 0 =
      -- Only standard queries (opcode 0) are supported.
      Just <$> reply (hId header) (hOpcode header) recursionDesired notImplemented questions []
  | otherwise = do
      answers <- answerAll forwarder recursionDesired questions
      Just <$> reply (hId header) 0 recursionDesired 0 questions answers
  where
    recursionDesired = hRecursionDesired header

-- | Asks about every question at once, so that several questions take no
-- longer than one. The answers still go out in question order.
answerAll :: Maybe Forwarder -> Bool -> [Question] -> IO [ResourceRecord]
answerAll forwarder recursionDesired questions = do
  pending <- forM questions $ \question -> do
    result <- newEmptyMVar
    _ <- forkIO (try (answersFor forwarder recursionDesired question) >>= putMVar result)
    pure result
  outcomes <- mapM takeMVar pending
  either failed (pure . concat) (sequence outcomes)
  where
    failed :: SomeException -> IO a
    failed _ = ioError (userError "couldn't resolve a question")

answersFor :: Maybe Forwarder -> Bool -> Question -> IO [ResourceRecord]
answersFor forwarder recursionDesired question = do
  upstream <- maybe (pure Nothing) (\f -> resolve f question recursionDesired) forwarder
  case upstream of
    Just records@(_ : _) -> pure records
    -- Nobody to ask, or they didn't know: answer A questions with a fixed address.
    _
      | qType question == typeA && qClass question == classIn -> pure [placeholder question]
      | otherwise -> pure []

reply :: Word16 -> Int -> Bool -> Int -> [Question] -> [ResourceRecord] -> IO ByteString
reply replyId opcode recursionDesired responseCode questions answers =
  either (ioError . userError) pure (toBytes (Message header questions answers [] []))
  where
    header = Header replyId True opcode False False recursionDesired False responseCode
