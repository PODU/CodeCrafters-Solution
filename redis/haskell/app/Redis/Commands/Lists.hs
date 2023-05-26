{-# LANGUAGE OverloadedStrings #-}

module Redis.Commands.Lists
  ( listHandlers
  , resolveRange
  ) where

import Control.Exception (finally, throwIO)
import Control.Monad (forM_, when)
import Data.ByteString (ByteString)
import Data.Foldable (toList)
import Data.Int (Int64)
import Data.IORef
import Data.List (foldl')
import qualified Data.Map.Strict as M
import Data.Maybe (fromMaybe)
import Data.Sequence (Seq, (<|), (|>))
import qualified Data.Sequence as Seq
import Redis.Database
import Redis.Numbers (intArg, longArg, parseDouble)
import Redis.Replication (recordWrite)
import Redis.Resp
import Redis.Types

listHandlers :: [(ByteString, Handler)]
listHandlers =
  [ ("RPUSH", push False)
  , ("LPUSH", push True)
  , ("LRANGE", lrange)
  , ("LLEN", \env _ args -> integer . maybe 0 Seq.length <$> (getList env =<< argAt args 1))
  , ("LPOP", lpop)
  , ("BLPOP", blpop)
  ]

push :: Bool -> Handler
push atFront env _ args = do
  key <- argAt args 1
  let values = drop 2 args
  when (null values) $ throwIO WrongArgs
  existing <- getList env key
  let list0 = fromMaybe Seq.empty existing
      list
        | atFront = foldl' (flip (<|)) list0 values -- so LPUSH a b c gives c b a
        | otherwise = foldl' (|>) list0 values
  dbPut env key (VList list)
  pure (integer (Seq.length list))

lrange :: Handler
lrange env _ args = do
  existing <- getList env =<< argAt args 1
  case existing of
    Nothing -> pure emptyArray
    Just list -> do
      start <- longArg =<< argAt args 2
      stop <- longArg =<< argAt args 3
      pure $ case resolveRange start stop (Seq.length list) of
        Nothing -> emptyArray
        Just (a, b) -> bulkArray (toList (Seq.take (b - a + 1) (Seq.drop a list)))

lpop :: Handler
lpop env _ args = do
  key <- argAt args 1
  existing <- getList env key
  if length args < 3
    then case existing of
      Nothing -> pure nullBulk
      Just list -> do
        taken <- removeFirst env key list 1
        pure (case taken of (v : _) -> bulk v; [] -> nullBulk)
    else do
      count <- intArg =<< argAt args 2
      when (count < 0) $ cmdError "ERR value is out of range, must be positive"
      case existing of
        Nothing -> pure nullArray
        Just list -> bulkArray <$> removeFirst env key list count

-- | Takes up to count elements off the front. Redis never keeps an empty list.
removeFirst :: Env -> ByteString -> Seq ByteString -> Int -> IO [ByteString]
removeFirst env key list count = do
  let (taken, rest) = Seq.splitAt count list
  if Seq.null rest
    then () <$ dbRemove env key
    else dbPut env key (VList rest)
  pure (toList taken)

-- | Whoever has waited longest for a key gets its next element.
blpop :: Handler
blpop env _ args = do
  when (length args < 3) $ throwIO WrongArgs
  let keys = take (length args - 2) (drop 1 args)
  seconds <- maybe (cmdError "ERR timeout is not a float or out of range") pure (parseDouble (last args))
  when (seconds < 0) $ cmdError "ERR timeout is negative"

  ticket <- newId env
  forM_ keys $ \key ->
    modifyIORef' (envWaiting env) (M.insertWith (\_ old -> old |> ticket) key (Seq.singleton ticket))
  now <- nowMillis
  let deadline
        | seconds == 0 = Nothing
        | otherwise = Just (now + ceiling (seconds * 1000) :: Int64)

      ready [] = pure Nothing
      ready (key : rest) = do
        existing <- getList env key
        queue <- M.lookup key <$> readIORef (envWaiting env)
        case existing of
          Just list | (queue >>= Seq.lookup 0) == Just ticket -> do
            taken <- removeFirst env key list 1
            case taken of
              (value : _) -> pure (Just (key, value))
              [] -> ready rest
          _ -> ready rest

      loop = do
        found <- ready keys
        case found of
          Just (key, value) -> do
            -- Replicas and the AOF get a plain pop. Replaying a BLPOP could block them.
            recordWrite env ["LPOP", key]
            pure (bulkArray [key, value])
          Nothing -> do
            t <- nowMillis
            case deadline of
              Just d | d - t <= 0 -> pure nullArray
              _ -> waitChange env deadline >> loop

      cleanup = do
        forM_ keys $ \key ->
          modifyIORef' (envWaiting env) (M.update (\q -> let q' = Seq.filter (/= ticket) q in if Seq.null q' then Nothing else Just q') key)
        signal env -- the next client in line may be able to go now
  loop `finally` cleanup

-- | Redis-style inclusive start and stop, where negative values count back
-- from the end, as real indexes. Nothing means the range is empty.
resolveRange :: Int64 -> Int64 -> Int -> Maybe (Int, Int)
resolveRange start0 stop0 len =
  let n = fromIntegral len :: Int64
      start = if start0 < 0 then max 0 (n + start0) else start0
      stop1 = if stop0 < 0 then n + stop0 else stop0
      stop = min stop1 (n - 1)
   in if start >= n || start > stop
        then Nothing
        else Just (fromIntegral start, fromIntegral stop)
