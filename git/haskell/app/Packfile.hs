{-# LANGUAGE OverloadedStrings #-}

-- | Unpacks a packfile into loose objects. A pack is "PACK", a version, an object
-- count, then the objects. Each one is either a whole object, or a delta: a
-- recipe for building it from another object in the pack.
-- See https://git-scm.com/docs/gitformat-pack
module Packfile
  ( unpackInto
  , applyDelta
  ) where

import qualified Codec.Compression.Zlib.Internal as ZI
import Control.Exception (SomeException, try)
import Control.Monad (foldM, when)
import Data.Bits (shiftL, shiftR, testBit, (.&.), (.|.))
import qualified Data.ByteString as BS
import qualified Data.ByteString.Lazy as BL
import qualified Data.Map.Strict as M
import Repository

data Resolved = Resolved
  { resolvedType :: String
  , resolvedContent :: BS.ByteString
  }

-- | A delta whose base is either an offset in the pack (OFS_DELTA) or a hash (REF_DELTA).
data PendingDelta = PendingDelta
  { deltaOffset :: Int
  , deltaBase :: Either Int String
  , deltaData :: BS.ByteString
  }

ofsDelta, refDelta :: Int
ofsDelta = 6 -- the base is given as a distance back in the pack
refDelta = 7 -- the base is given by its hash

typeName :: Int -> String
typeName 1 = "commit"
typeName 2 = "tree"
typeName 3 = "blob"
typeName _ = "tag"

-- | Writes every object in the pack to the repository. Returns how many there were.
unpackInto :: BS.ByteString -> Repository -> IO Int
unpackInto pack repo = do
  when (BS.length pack < 12 || BS.take 4 pack /= "PACK") $
    failWith "server didn't send a packfile"
  let count = foldl (\acc b -> acc * 256 + fromIntegral b) 0 (BS.unpack (BS.take 4 (BS.drop 8 pack)))
  (byOffset, byHash, pending) <- readObjects count 12 M.empty M.empty []
  resolveAll byOffset byHash (reverse pending)
  return count
  where
    byteAt :: Int -> Int
    byteAt i = fromIntegral (BS.index pack i)

    readObjects
      :: Int -> Int -> M.Map Int Resolved -> M.Map String Resolved -> [PendingDelta]
      -> IO (M.Map Int Resolved, M.Map String Resolved, [PendingDelta])
    readObjects 0 _ byOffset byHash pending = return (byOffset, byHash, pending)
    readObjects remaining offset byOffset byHash pending = do
      let first = byteAt offset
          kind = (first `shiftR` 4) .&. 0x07
          (size, afterHeader) = readSize first (offset + 1)
          continue = readObjects (remaining - 1)
      if kind == ofsDelta
        then do
          let (distance, afterDistance) = readOffsetDistance afterHeader
          (delta, next) <- inflate afterDistance size
          continue next byOffset byHash (PendingDelta offset (Left (offset - distance)) delta : pending)
        else
          if kind == refDelta
            then do
              let baseHash = toHex (BS.take 20 (BS.drop afterHeader pack))
              (delta, next) <- inflate (afterHeader + 20) size
              continue next byOffset byHash (PendingDelta offset (Right baseHash) delta : pending)
            else
              if kind >= 1 && kind <= 4
                then do
                  (content, next) <- inflate afterHeader size
                  let object = Resolved (typeName kind) content
                  hash <- writeObject repo (resolvedType object) content
                  continue next (M.insert offset object byOffset) (M.insert hash object byHash) pending
                else failWith ("unknown object type " ++ show kind ++ " in pack")

    -- The size is a varint whose first 4 bits share a byte with the type.
    readSize :: Int -> Int -> (Int, Int)
    readSize first = go (first .&. 0x0F) 4 first
      where
        go size shift b position
          | b .&. 0x80 == 0 = (size, position)
          | otherwise =
              let next = byteAt position
               in go (size .|. ((next .&. 0x7F) `shiftL` shift)) (shift + 7) next (position + 1)

    -- The OFS_DELTA distance has its own varint flavour: each continuation adds
    -- one before shifting, so that no two encodings mean the same number.
    readOffsetDistance :: Int -> (Int, Int)
    readOffsetDistance position = go (first .&. 0x7F) first (position + 1)
      where
        first = byteAt position
        go distance b next
          | b .&. 0x80 == 0 = (distance, next)
          | otherwise =
              let b' = byteAt next
               in go (((distance + 1) `shiftL` 7) .|. (b' .&. 0x7F)) b' (next + 1)

    -- Inflates the zlib stream at a position, and returns where it ended.
    inflate :: Int -> Int -> IO (BS.ByteString, Int)
    inflate position expectedSize =
      case inflateExact (BS.drop position pack) of
        Left problem -> failWith ("corrupt object in pack: " ++ problem)
        Right (output, used)
          | BS.length output /= expectedSize -> failWith "pack ended in the middle of an object"
          | otherwise -> return (output, position + used)

    -- A delta's base may itself be a delta, so keep going until nothing more can be resolved.
    resolveAll :: M.Map Int Resolved -> M.Map String Resolved -> [PendingDelta] -> IO ()
    resolveAll _ _ [] = return ()
    resolveAll byOffset byHash pending = do
      (byOffset', byHash', waiting) <- foldM resolveOne (byOffset, byHash, []) pending
      when (length waiting == length pending) $
        failWith (show (length waiting) ++ " delta(s) in the pack have no base object")
      resolveAll byOffset' byHash' (reverse waiting)

    resolveOne (byOffset, byHash, waiting) delta = do
      base <- case deltaBase delta of
        Left baseOffset -> return (M.lookup baseOffset byOffset)
        Right baseHash -> maybe (fromRepository baseHash) (return . Just) (M.lookup baseHash byHash)
      case base of
        Nothing -> return (byOffset, byHash, delta : waiting)
        Just object -> do
          content <- either failWith return (applyDelta (resolvedContent object) (deltaData delta))
          let resolved = Resolved (resolvedType object) content
          hash <- writeObject repo (resolvedType resolved) content
          return (M.insert (deltaOffset delta) resolved byOffset, M.insert hash resolved byHash, waiting)

    fromRepository :: String -> IO (Maybe Resolved)
    fromRepository hash = do
      result <- try (readObject repo hash) :: IO (Either SomeException GitObject)
      return (either (const Nothing) (\o -> Just (Resolved (objectType o) (objectContent o))) result)

-- | Inflates one zlib stream from the front of the input. Returns the output and
-- exactly how many compressed bytes the stream used: the pack has no lengths, so
-- this is the only way to find where the next object starts.
inflateExact :: BS.ByteString -> Either String (BS.ByteString, Int)
inflateExact input =
  fmap finish $
    ZI.foldDecompressStreamWithInput
      (\chunk rest -> fmap (\(chunks, leftover) -> (chunk : chunks, leftover)) rest)
      (\leftover -> Right ([], leftover))
      (Left . show)
      (ZI.decompressST ZI.zlibFormat ZI.defaultDecompressParams)
      (BL.fromStrict input)
  where
    finish (chunks, leftover) = (BS.concat chunks, BS.length input - fromIntegral (BL.length leftover))

-- | A delta starts with the base's size and the result's size, then a list of
-- instructions: copy a range out of the base, or insert new bytes taken from the delta itself.
applyDelta :: BS.ByteString -> BS.ByteString -> Either String BS.ByteString
applyDelta base delta = do
  let (baseSize, afterBase) = varint 0
      (resultSize, start) = varint afterBase
  when (baseSize /= BS.length base) $
    Left ("delta expects a base of " ++ show baseSize ++ " bytes, got " ++ show (BS.length base))
  pieces <- go start []
  let result = BS.concat (reverse pieces)
  when (BS.length result /= resultSize) $
    Left ("delta produced " ++ show (BS.length result) ++ " bytes, expected " ++ show resultSize)
  return result
  where
    at :: Int -> Int
    at i = fromIntegral (BS.index delta i)

    -- A plain little-endian varint, as used for the two sizes at the start of a delta.
    varint :: Int -> (Int, Int)
    varint = loop 0 0
      where
        loop value shift i =
          let b = at i
              value' = value .|. ((b .&. 0x7F) `shiftL` shift)
           in if b .&. 0x80 /= 0 then loop value' (shift + 7) (i + 1) else (value', i + 1)

    -- Reads the little-endian bytes whose presence the given instruction bits announce.
    gather :: Int -> [Int] -> Int -> (Int, Int)
    gather instruction bits position = foldl step (0, position) (zip bits [0 ..])
      where
        step (value, i) (bit, k)
          | testBit instruction bit = (value .|. (at i `shiftL` (8 * k)), i + 1)
          | otherwise = (value, i)

    go :: Int -> [BS.ByteString] -> Either String [BS.ByteString]
    go i pieces
      | i >= BS.length delta = Right pieces
      | otherwise =
          let instruction = at i
           in if instruction .&. 0x80 /= 0
                then do
                  -- Copy. The low 4 bits say which offset bytes follow, the next 3 which size bytes.
                  let (offset, afterOffset) = gather instruction [0 .. 3] (i + 1)
                      (rawSize, next) = gather instruction [4 .. 6] afterOffset
                      -- zero means 64 KiB, the one size that doesn't fit in the bits
                      size = if rawSize == 0 then 0x10000 else rawSize
                  when (offset + size > BS.length base) $ Left "delta copies past the end of its base"
                  go next (BS.take size (BS.drop offset base) : pieces)
                else
                  if instruction /= 0
                    then do
                      -- Insert the next `instruction` bytes of the delta as they are.
                      when (i + 1 + instruction > BS.length delta) $ Left "delta insert runs past its end"
                      go (i + 1 + instruction) (BS.take instruction (BS.drop (i + 1) delta) : pieces)
                    else Left "delta contains a reserved zero instruction"
