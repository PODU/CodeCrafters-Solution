{-# LANGUAGE OverloadedStrings #-}

-- | The shared state of the server and the small helpers every command uses.
module Redis.Types
  ( StreamId (..)
  , StreamEntry (..)
  , Stream (..)
  , ZSet (..)
  , Value (..)
  , Client (..)
  , User (..)
  , Aof (..)
  , Env (..)
  , Handler
  , CommandError (..)
  , cmdError
  , wrongType
  , argAt
  , upperB
  , lowerB
  , showB
  , newId
  , zeroId
  , emptyStream
  , emptyZSet
  ) where

import Control.Concurrent.MVar (MVar)
import Control.Concurrent.STM (TVar)
import Control.Exception (Exception, throwIO)
import Data.ByteString (ByteString)
import qualified Data.ByteString as BS
import qualified Data.ByteString.Char8 as BC
import Data.IORef (IORef, atomicModifyIORef')
import Data.Int (Int64)
import qualified Data.Map.Strict as M
import Data.Sequence (Seq)
import qualified Data.Sequence as Seq
import qualified Data.Set as S
import Network.Socket (Socket)
import System.IO (Handle)

-- | A stream entry ID: milliseconds, then a sequence number.
data StreamId = StreamId !Int64 !Int64
  deriving (Eq, Ord, Show)

data StreamEntry = StreamEntry
  { seId :: !StreamId
  , seFields :: [ByteString]
  }

data Stream = Stream
  { stEntries :: !(Seq StreamEntry)
  , stLast :: !StreamId
  }

-- | Two views of the same members: one to look up a score, one to keep the order.
data ZSet = ZSet
  { zsScores :: !(M.Map ByteString Double)
  , zsOrdered :: !(S.Set (Double, ByteString))
  }

data Value
  = VString !ByteString
  | VList !(Seq ByteString)
  | VZSet !ZSet
  | VStream !Stream

-- | Everything we track about one connection.
data Client = Client
  { cId :: !Int
  , cConn :: Maybe (MVar (), Socket)
  -- ^ The write lock and socket, or Nothing for internal work like AOF replay.
  , cAuth :: IORef Bool
  , cUser :: IORef ByteString
  , cQueue :: IORef (Maybe [[ByteString]])
  -- ^ Commands waiting for EXEC, newest first. Nothing outside MULTI.
  , cRejected :: IORef Bool
  , cWatched :: IORef (M.Map ByteString Int)
  , cChannels :: IORef [ByteString]
  -- ^ Subscribed channels, in the order they were joined.
  , cAck :: IORef Int64
  -- ^ For a replica connected to us: the offset it last acknowledged.
  }

data User = User
  { uNoPass :: !Bool
  , uHashes :: [ByteString]
  }

data Aof = Aof
  { aofHandle :: Handle
  , aofAlways :: Bool
  }

-- | The whole server. The IORefs are only touched while holding 'envLock',
-- which makes every command atomic, like Redis's single thread.
data Env = Env
  { envConfig :: M.Map String String
  , envLock :: MVar ()
  , envSignal :: TVar Int
  -- ^ Bumped on every change, so blocked commands wake up and look again.
  , envValues :: IORef (M.Map ByteString Value)
  , envExpires :: IORef (M.Map ByteString Int64)
  , envVersions :: IORef (M.Map ByteString Int)
  , envWaiting :: IORef (M.Map ByteString (Seq Int))
  -- ^ BLPOP tickets per key, longest waiting first.
  , envNextId :: IORef Int
  , envSubscribers :: IORef (M.Map ByteString (M.Map Int Client))
  , envUsers :: IORef (M.Map ByteString User)
  , envReplicas :: IORef [Client]
  , envOffset :: IORef Int64
  , envIsReplica :: Bool
  , envAof :: IORef (Maybe Aof)
  , envReplaying :: IORef Bool
  }

-- | Runs a command. The empty string means "send nothing back".
type Handler = Env -> Client -> [ByteString] -> IO ByteString

-- | Thrown from inside a command and turned into an error reply.
data CommandError
  = CommandError ByteString
  | WrongArgs
  | NotInteger
  deriving (Show)

instance Exception CommandError

cmdError :: ByteString -> IO a
cmdError = throwIO . CommandError

wrongType :: IO a
wrongType = cmdError "WRONGTYPE Operation against a key holding the wrong kind of value"

-- | The argument at an index, or the wrong-number-of-arguments error.
argAt :: [ByteString] -> Int -> IO ByteString
argAt xs i = case drop i xs of
  (x : _) | i >= 0 -> pure x
  _ -> throwIO WrongArgs

upperB :: ByteString -> ByteString
upperB = BS.map (\w -> if w >= 97 && w <= 122 then w - 32 else w)

lowerB :: ByteString -> ByteString
lowerB = BS.map (\w -> if w >= 65 && w <= 90 then w + 32 else w)

showB :: Show a => a -> ByteString
showB = BC.pack . show

newId :: Env -> IO Int
newId env = atomicModifyIORef' (envNextId env) (\n -> (n + 1, n))

zeroId :: StreamId
zeroId = StreamId 0 0

emptyStream :: Stream
emptyStream = Stream Seq.empty zeroId

emptyZSet :: ZSet
emptyZSet = ZSet M.empty S.empty
