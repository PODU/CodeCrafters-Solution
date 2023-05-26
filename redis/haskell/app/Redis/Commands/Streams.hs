{-# LANGUAGE OverloadedStrings #-}

module Redis.Commands.Streams (streamHandlers) where

import Control.Exception (throwIO)
import Control.Monad (forM, when)
import Data.ByteString (ByteString)
import qualified Data.ByteString as BS
import qualified Data.ByteString.Char8 as BC
import Data.Foldable (toList)
import Data.Int (Int64)
import Data.Maybe (catMaybes, fromMaybe)
import qualified Data.Sequence as Seq
import Redis.Database
import Redis.Numbers (longArg, parseLong)
import Redis.Resp
import Redis.Types

streamHandlers :: [(ByteString, Handler)]
streamHandlers =
  [ ("XADD", xadd)
  , ("XRANGE", xrange)
  , ("XREAD", xread)
  ]

showId :: StreamId -> ByteString
showId (StreamId ms sq) = BS.concat [showB ms, "-", showB sq]

maxId :: StreamId
maxId = StreamId maxBound maxBound

xadd :: Handler
xadd env _ args = do
  key <- argAt args 1
  let fields = drop 3 args
  when (null fields || odd (length fields)) $ throwIO WrongArgs
  existing <- getStream env key
  requested <- argAt args 2
  now <- nowMillis
  -- Work the ID out before creating anything, so a rejected XADD leaves no empty stream.
  sid <- either cmdError pure (nextId now requested (maybe zeroId stLast existing))
  let stream = fromMaybe emptyStream existing
  dbPut env key (VStream (Stream (stEntries stream Seq.|> StreamEntry sid fields) sid))
  pure (bulk (showId sid))

-- | The three ways to give an ID: 5-3, 5-* and *.
nextId :: Int64 -> ByteString -> StreamId -> Either ByteString StreamId
nextId now requested lastId@(StreamId lastMs lastSeq)
  | requested == "*" =
      let ms = max now lastMs
       in check (StreamId ms (if ms == lastMs then lastSeq + 1 else 0))
  | otherwise = do
      let (msPart, rest) = BC.break (== '-') requested
          seqPart = if BS.null rest then "0" else BS.drop 1 rest
      ms <- parsePart msPart
      sid <-
        if seqPart == "*"
          then -- Time 0 starts at sequence 1, because 0-0 isn't a valid ID.
            pure (StreamId ms (if ms == lastMs then lastSeq + 1 else if ms == 0 then 1 else 0))
          else StreamId ms <$> parsePart seqPart
      check sid
  where
    check sid
      | sid == zeroId = Left "ERR The ID specified in XADD must be greater than 0-0"
      | sid <= lastId = Left "ERR The ID specified in XADD is equal or smaller than the target stream top item"
      | otherwise = Right sid

parsePart :: ByteString -> Either ByteString Int64
parsePart text = case parseLong text of
  Just n | n >= 0 -> Right n
  _ -> Left "ERR Invalid stream ID specified as stream command argument"

-- | Range ends: - and + for the very start and end; a bare time means all of its sequences.
parseBound :: Bool -> ByteString -> Either ByteString StreamId
parseBound isEnd text
  | text == "-" = Right zeroId
  | text == "+" = Right maxId
  | otherwise = case BC.break (== '-') text of
      (ms, rest)
        | BS.null rest -> StreamId <$> parsePart ms <*> pure (if isEnd then maxBound else 0)
        | otherwise -> StreamId <$> parsePart ms <*> parsePart (BS.drop 1 rest)

encodeEntry :: StreamEntry -> ByteString
encodeEntry e = array [bulk (showId (seId e)), bulkArray (seFields e)]

xrange :: Handler
xrange env _ args = do
  existing <- getStream env =<< argAt args 1
  start <- either cmdError pure . parseBound False =<< argAt args 2
  end <- either cmdError pure . parseBound True =<< argAt args 3
  pure $ case existing of
    Nothing -> emptyArray
    Just stream ->
      array
        [ encodeEntry e
        | e <- toList (stEntries stream)
        , seId e >= start
        , seId e <= end
        ]

-- | XREAD [BLOCK ms] [COUNT n] STREAMS key1 key2 ... id1 id2 ...
xread :: Handler
xread env _ args = do
  let n = length args
      options i block
        | i >= n = pure (block, Nothing)
        | otherwise = case upperB (args !! i) of
            "BLOCK" -> do
              b <- longArg =<< argAt args (i + 1)
              options (i + 2) (Just b)
            "COUNT" -> options (i + 2) block -- accepted, but we always return everything
            "STREAMS" -> pure (block, Just i)
            _ -> cmdError "ERR syntax error"
  (blockMillis, streamsAt) <- options 1 Nothing
  let remaining = maybe n (\s -> n - s - 1) streamsAt
  when (streamsAt == Nothing || remaining == 0 || odd remaining) $
    cmdError "ERR Unbalanced 'xread' list of streams: for each stream key an ID must be specified."
  let s = fromMaybe 0 streamsAt
      count = remaining `div` 2
      keys = take count (drop (s + 1) args)
      ids = drop (s + 1 + count) args
  after <- forM (zip keys ids) $ \(key, i) ->
    if i == "$"
      then -- only what arrives from now on, so pin it to today's last ID
        maybe zeroId stLast <$> getStream env key
      else either cmdError pure (parseBound False i)
  now <- nowMillis
  let deadline = case blockMillis of
        Just b | b /= 0 -> Just (now + b)
        _ -> Nothing
      loop = do
        found <- newEntries env keys after
        if not (null found)
          then pure (array found)
          else case blockMillis of
            Nothing -> pure nullArray
            Just _ -> do
              t <- nowMillis
              case deadline of
                Just d | d - t <= 0 -> pure nullArray
                _ -> waitChange env deadline >> loop
  loop

newEntries :: Env -> [ByteString] -> [StreamId] -> IO [ByteString]
newEntries env keys after = fmap catMaybes $ forM (zip keys after) $ \(key, since) -> do
  existing <- getStream env key
  pure $ case existing of
    Nothing -> Nothing
    Just stream ->
      case [encodeEntry e | e <- toList (stEntries stream), seId e > since] of
        [] -> Nothing
        entries -> Just (array [bulk key, array entries])
