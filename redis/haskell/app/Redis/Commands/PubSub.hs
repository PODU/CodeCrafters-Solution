{-# LANGUAGE OverloadedStrings #-}

module Redis.Commands.PubSub
  ( pubSubHandlers
  , unsubscribeAll
  ) where

import Control.Exception (throwIO)
import Control.Monad (forM, forM_, when)
import Data.ByteString (ByteString)
import qualified Data.ByteString as BS
import Data.IORef
import qualified Data.Map.Strict as M
import Redis.Client (clientSend)
import Redis.Resp
import Redis.Types

pubSubHandlers :: [(ByteString, Handler)]
pubSubHandlers =
  [ ("SUBSCRIBE", subscribe)
  , ("UNSUBSCRIBE", unsubscribe)
  , ("PUBLISH", publish)
  ]

confirmation :: ByteString -> ByteString -> Client -> IO ByteString
confirmation kind channel c = do
  count <- length <$> readIORef (cChannels c)
  pure (array [bulk kind, bulk channel, integer count])

-- | One confirmation per channel, all sent back together.
subscribe :: Handler
subscribe env c args = do
  let channels = drop 1 args
  when (null channels) $ throwIO WrongArgs
  replies <- forM channels $ \channel -> do
    modifyIORef' (cChannels c) (\cs -> if channel `elem` cs then cs else cs ++ [channel])
    modifyIORef' (envSubscribers env) (M.insertWith M.union channel (M.singleton (cId c) c))
    confirmation "subscribe" channel c
  pure (BS.concat replies)

-- | With no channels named, it means every channel we're in.
unsubscribe :: Handler
unsubscribe env c args = do
  channels <- if length args > 1 then pure (drop 1 args) else readIORef (cChannels c)
  if null channels
    then pure (array [bulk "unsubscribe", nullBulk, integer (0 :: Int)])
    else do
      replies <- forM channels $ \channel -> do
        leave env c channel
        confirmation "unsubscribe" channel c
      pure (BS.concat replies)

publish :: Handler
publish env _ args = do
  channel <- argAt args 1
  listeners <- M.findWithDefault M.empty channel <$> readIORef (envSubscribers env)
  message <- bulkArray . (\m -> ["message", channel, m]) <$> argAt args 2
  forM_ (M.elems listeners) (`clientSend` message)
  pure (integer (M.size listeners))

unsubscribeAll :: Env -> Client -> IO ()
unsubscribeAll env c = readIORef (cChannels c) >>= mapM_ (leave env c)

leave :: Env -> Client -> ByteString -> IO ()
leave env c channel = do
  modifyIORef' (cChannels c) (filter (/= channel))
  modifyIORef' (envSubscribers env) (M.update dropClient channel)
  where
    dropClient listeners =
      let rest = M.delete (cId c) listeners
       in if M.null rest then Nothing else Just rest
