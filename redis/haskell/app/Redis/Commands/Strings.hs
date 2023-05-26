{-# LANGUAGE ScopedTypeVariables #-}
{-# LANGUAGE OverloadedStrings #-}

-- | Plain string keys, plus the commands that work on any key.
module Redis.Commands.Strings
  ( stringHandlers
  , globMatch
  , compileGlob
  ) where

import Control.Exception (throwIO)
import Data.ByteString (ByteString)
import qualified Data.ByteString as BS
import Data.Int (Int64)
import Data.Word (Word8)
import Redis.Database
import Redis.Numbers (longArg, parseLong)
import Redis.Resp
import Redis.Types

stringHandlers :: [(ByteString, Handler)]
stringHandlers =
  [ ("SET", set)
  , ("GET", \env _ args -> maybe nullBulk bulk <$> (getString env =<< argAt args 1))
  , ("DEL", del)
  , ("INCR", incr)
  , ("TYPE", \env _ args -> simple <$> (typeOf env =<< argAt args 1))
  , ("KEYS", keys)
  ]

set :: Handler
set env _ args = do
  key <- argAt args 1
  deadline <- options (drop 3 args) Nothing
  value <- argAt args 2
  dbPut env key (VString value)
  dbExpireAt env key deadline
  pure ok
  where
    options :: [ByteString] -> Maybe Int64 -> IO (Maybe Int64)
    options [] d = pure d
    options (o : rest) _ = case upperB o of
      "EX" -> after rest 1000
      "PX" -> after rest 1
      _ -> cmdError "ERR syntax error"
    after (v : rest) scale = do
      n <- longArg v
      now <- nowMillis
      options rest (Just (now + n * scale))
    after [] _ = throwIO WrongArgs

del :: Handler
del env _ args = do
  if length args < 2 then throwIO WrongArgs else pure ()
  removed <- mapM (dbRemove env) (drop 1 args)
  pure (integer (length (filter id removed)))

incr :: Handler
incr env _ args = do
  key <- argAt args 1
  current <- getString env key
  let next = case current of
        Nothing -> Just 1
        Just s -> case parseLong s of
          Just n | n < maxBound -> Just (n + 1)
          _ -> Nothing
  case next of
    Nothing -> cmdError "ERR value is not an integer or out of range"
    Just (n :: Int64) -> do
      dbPut env key (VString (showB n))
      pure (integer n)

keys :: Handler
keys env _ args = do
  pat <- compileGlob <$> argAt args 1
  all' <- dbKeys env
  pure (bulkArray (filter (globMatch pat) all'))

-- | Redis patterns: * for anything, ? for one byte, [abc] or [a-z] for a set,
-- \ to escape.
data Glob
  = GAny
  | GOne
  | GSet [(Word8, Word8)]
  | GLit Word8

compileGlob :: ByteString -> [Glob]
compileGlob = go . BS.unpack
  where
    go [] = []
    go (42 : rest) = GAny : go rest
    go (63 : rest) = GOne : go rest
    go (91 : rest) = case break (== 93) rest of
      (members, _ : after) -> GSet (ranges members) : go after
      (_, []) -> GLit 91 : go rest
    go (92 : c : rest) = GLit c : go rest
    go [92] = []
    go (c : rest) = GLit c : go rest
    ranges (a : 45 : b : rest) = (a, b) : ranges rest
    ranges (a : rest) = (a, a) : ranges rest
    ranges [] = []

globMatch :: [Glob] -> ByteString -> Bool
globMatch [] s = BS.null s
globMatch (GAny : ps) s = any (globMatch ps) (BS.tails s)
globMatch (p : ps) s = case BS.uncons s of
  Nothing -> False
  Just (c, rest) -> one p c && globMatch ps rest
  where
    one GOne _ = True
    one (GLit x) c = x == c
    one (GSet rs) c = any (\(lo, hi) -> c >= lo && c <= hi) rs
    one GAny _ = True
