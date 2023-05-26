{-# LANGUAGE OverloadedStrings #-}

-- | Sorted sets: members ordered by score, ties broken by the member's bytes.
module Redis.Commands.SortedSets
  ( sortedSetHandlers
  , zsAdd
  , zsScore
  , zsMembers
  ) where

import Control.Exception (throwIO)
import Control.Monad (when)
import Data.ByteString (ByteString)
import Data.List (foldl')
import qualified Data.Map.Strict as M
import Data.Maybe (fromMaybe)
import qualified Data.Set as S
import Redis.Commands.Lists (resolveRange)
import Redis.Database
import Redis.Numbers (formatNumber, longArg, parseDouble)
import Redis.Resp
import Redis.Types

sortedSetHandlers :: [(ByteString, Handler)]
sortedSetHandlers =
  [ ("ZADD", zadd)
  , ("ZRANK", zrank)
  , ("ZRANGE", zrange)
  , ("ZCARD", \env _ args -> integer . maybe 0 (M.size . zsScores) <$> (getZSet env =<< argAt args 1))
  , ("ZSCORE", zscore)
  , ("ZREM", zrem)
  ]

-- | True when the member is new, False when only its score changed.
zsAdd :: ByteString -> Double -> ZSet -> (Bool, ZSet)
zsAdd name score (ZSet scores ordered) = case M.lookup name scores of
  Nothing -> (True, ZSet (M.insert name score scores) (S.insert (score, name) ordered))
  Just old ->
    (False, ZSet (M.insert name score scores) (S.insert (score, name) (S.delete (old, name) ordered)))

zsRemove :: ByteString -> ZSet -> (Bool, ZSet)
zsRemove name z@(ZSet scores ordered) = case M.lookup name scores of
  Nothing -> (False, z)
  Just old -> (True, ZSet (M.delete name scores) (S.delete (old, name) ordered))

zsScore :: ByteString -> ZSet -> Maybe Double
zsScore name = M.lookup name . zsScores

-- | Every member with its score, in order.
zsMembers :: ZSet -> [(ByteString, Double)]
zsMembers = map (\(s, m) -> (m, s)) . S.toAscList . zsOrdered

zadd :: Handler
zadd env _ args = do
  key <- argAt args 1
  let pairs = drop 2 args
  when (null pairs || odd (length pairs)) $ throwIO WrongArgs
  -- Parse every score first so a bad one leaves the set untouched.
  scored <- mapM (\(s, m) -> (\v -> (m, v)) <$> parseScore s) (twos pairs)
  existing <- getZSet env key
  let step (added, z) (m, v) = let (new, z') = zsAdd m v z in (if new then added + 1 else added, z')
      (count, result) = foldl' step (0 :: Int, fromMaybe emptyZSet existing) scored
  dbPut env key (VZSet result)
  pure (integer count)
  where
    twos (a : b : rest) = (a, b) : twos rest
    twos _ = []

parseScore :: ByteString -> IO Double
parseScore text = case lowerB text of
  "inf" -> pure (1 / 0)
  "+inf" -> pure (1 / 0)
  "-inf" -> pure (-1 / 0)
  _ -> case parseDouble text of
    Just v | not (isNaN v) -> pure v
    _ -> cmdError "ERR value is not a valid float"

zrank :: Handler
zrank env _ args = do
  existing <- getZSet env =<< argAt args 1
  case existing of
    Nothing -> pure nullBulk
    Just z -> do
      member <- argAt args 2
      pure $ case zsScore member z of
        Nothing -> nullBulk
        Just score -> maybe nullBulk integer (S.lookupIndex (score, member) (zsOrdered z))

zrange :: Handler
zrange env _ args = do
  existing <- getZSet env =<< argAt args 1
  case existing of
    Nothing -> pure emptyArray
    Just z -> do
      start <- longArg =<< argAt args 2
      stop <- longArg =<< argAt args 3
      pure $ case resolveRange start stop (M.size (zsScores z)) of
        Nothing -> emptyArray
        Just (a, b) -> bulkArray (map snd (S.toAscList (S.take (b - a + 1) (S.drop a (zsOrdered z)))))

zscore :: Handler
zscore env _ args = do
  existing <- getZSet env =<< argAt args 1
  case existing of
    Nothing -> pure nullBulk
    Just z -> do
      member <- argAt args 2
      pure (maybe nullBulk (bulk . formatNumber) (zsScore member z))

zrem :: Handler
zrem env _ args = do
  key <- argAt args 1
  existing <- getZSet env key
  case existing of
    Nothing -> pure (integer (0 :: Int))
    Just z -> do
      let step (n, s) m = let (gone, s') = zsRemove m s in (if gone then n + 1 else n, s')
          (removed, result) = foldl' step (0 :: Int, z) (drop 2 args)
      if M.null (zsScores result)
        then () <$ dbRemove env key
        else when (removed > 0) $ dbPut env key (VZSet result)
      pure (integer removed)
