-- | Passes questions on to another DNS server. That server only answers
-- messages with a single question in them, so each question goes on its own.
module Forwarder (Forwarder, newForwarder, resolve) where

import Control.Exception (bracket)
import Data.Foldable (toList)
import Message
import Network.Socket
  ( AddrInfo (addrAddress, addrFamily, addrSocketType)
  , Family
  , HostName
  , PortNumber
  , SockAddr
  , SocketType (Datagram)
  , close
  , defaultHints
  , defaultProtocol
  , getAddrInfo
  , socket
  )
import Network.Socket.ByteString (recvFrom, sendAllTo)
import System.Random (randomRIO)
import System.Timeout (timeout)

-- | The upstream server's address, looked up once at startup.
data Forwarder = Forwarder Family SockAddr

-- | Clients usually give up after about two seconds, so leave time to answer them anyway. In microseconds.
timeoutMicros :: Int
timeoutMicros = 1000 * 1000

-- | An empty host means this machine, as it does in Java.
newForwarder :: HostName -> PortNumber -> IO Forwarder
newForwarder host port = do
  found <- getAddrInfo (Just defaultHints {addrSocketType = Datagram}) hostName (Just (show port))
  case toList found of
    addr : _ -> pure (Forwarder (addrFamily addr) (addrAddress addr))
    [] -> ioError (userError ("no address for " ++ host))
  where
    hostName = if null host then Nothing else Just host

-- | The upstream server's answers to one question, or Nothing if it never replied.
resolve :: Forwarder -> Question -> Bool -> IO (Maybe [ResourceRecord])
resolve (Forwarder family upstream) question recursionDesired = do
  -- A fresh ID for each query, so a late reply to some earlier query can't be mistaken for this one.
  queryId <- randomRIO (0, 0xFFFF)
  let header = Header queryId False 0 False False recursionDesired False 0
  bytes <- either (ioError . userError) pure (toBytes (Message header [question] [] [] []))

  -- Each query gets its own socket, so replies can't get mixed up between threads.
  bracket (socket family Datagram defaultProtocol) close $ \sock -> do
    sendAllTo sock bytes upstream
    -- The timeout covers the whole wait, so stray packets can't stretch it.
    timeout timeoutMicros (awaitReply sock queryId)
  where
    awaitReply sock queryId = do
      (packet, _) <- recvFrom sock 4096
      case parse packet of
        Right reply
          | hResponse (msgHeader reply) && hId (msgHeader reply) == queryId -> pure (msgAnswers reply)
        _ -> awaitReply sock queryId -- garbled, or not the reply we're waiting for
