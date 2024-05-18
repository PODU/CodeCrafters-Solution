-- | A DNS message: a 12-byte header, then the question, answer, authority and
-- additional sections. The wire format is in RFC 1035, section 4.1.
module Message
  ( Message (..)
  , Header (..)
  , Question (..)
  , ResourceRecord (..)
  , typeA
  , classIn
  , parse
  , toBytes
  ) where

import Control.Monad (ap, liftM, replicateM)
import Data.Bits (shiftL, shiftR, testBit, (.&.), (.|.))
import Data.ByteString (ByteString)
import qualified Data.ByteString as BS
import Data.ByteString.Builder (Builder, byteString, string8, toLazyByteString, word16BE, word32BE, word8)
import qualified Data.ByteString.Char8 as BC
import qualified Data.ByteString.Lazy as BL
import Data.List (dropWhileEnd, intercalate)
import Data.Maybe (fromMaybe)
import Data.Word (Word16, Word32)

data Message = Message
  { msgHeader :: Header
  , msgQuestions :: [Question]
  , msgAnswers :: [ResourceRecord]
  , msgAuthorities :: [ResourceRecord]
  , msgAdditionals :: [ResourceRecord]
  }

-- | Only the flags. The section counts come from the lists when the message is written.
data Header = Header
  { hId :: Word16
  , hResponse :: Bool
  , hOpcode :: Int
  , hAuthoritative :: Bool
  , hTruncated :: Bool
  , hRecursionDesired :: Bool
  , hRecursionAvailable :: Bool
  , hResponseCode :: Int
  }

-- | Names are kept as single-byte text, one Char per byte.
data Question = Question
  { qName :: String
  , qType :: Word16
  , qClass :: Word16
  }

-- | The data is kept as raw bytes: for an A record, the four bytes of the address.
data ResourceRecord = ResourceRecord
  { rrName :: String
  , rrType :: Word16
  , rrClass :: Word16
  , rrTtl :: Word32
  , rrData :: ByteString
  }

typeA, classIn :: Word16
typeA = 1
classIn = 1

-- | Fails with a description of what's wrong when the packet isn't a well-formed message.
parse :: ByteString -> Either String Message
parse packet = fst <$> runReader message packet 0
  where
    message = do
      header <- readHeader
      questionCount <- u16
      answerCount <- u16
      authorityCount <- u16
      additionalCount <- u16
      Message header
        <$> replicateM (fromIntegral questionCount) (Question <$> name <*> u16 <*> u16)
        <*> records answerCount
        <*> records authorityCount
        <*> records additionalCount

    readHeader = do
      headerId <- u16
      bits <- u16
      pure
        Header
          { hId = headerId
          , hResponse = testBit bits 15
          , hOpcode = fromIntegral (bits `shiftR` 11 .&. 0xF)
          , hAuthoritative = testBit bits 10
          , hTruncated = testBit bits 9
          , hRecursionDesired = testBit bits 8
          , hRecursionAvailable = testBit bits 7
          , hResponseCode = fromIntegral (bits .&. 0xF)
          }

-- | Reads from the whole packet, starting at a position, and gives back the position it stopped at.
-- The whole packet stays in view because compression pointers can point anywhere earlier in it.
newtype Reader a = Reader {runReader :: ByteString -> Int -> Either String (a, Int)}

instance Functor Reader where
  fmap = liftM

instance Applicative Reader where
  pure x = Reader $ \_ position -> Right (x, position)
  (<*>) = ap

instance Monad Reader where
  Reader m >>= k = Reader $ \packet position -> do
    (x, next) <- m packet position
    runReader (k x) packet next

-- | One byte, widened so that u16 can shift it.
u8 :: Reader Word16
u8 = Reader $ \packet position ->
  if position >= BS.length packet
    then Left "message ends early"
    else Right (fromIntegral (BS.index packet position), position + 1)

u16 :: Reader Word16
u16 = do
  high <- u8
  low <- u8
  pure (high `shiftL` 8 .|. low)

u32 :: Reader Word32
u32 = do
  high <- u16
  low <- u16
  pure (fromIntegral high `shiftL` 16 .|. fromIntegral low)

records :: Word16 -> Reader [ResourceRecord]
records count = replicateM (fromIntegral count) $ do
  recordName <- name
  recordType <- u16
  recordClass <- u16
  ttl <- u32
  dataLength <- u16
  ResourceRecord recordName recordType recordClass ttl <$> bytes (fromIntegral dataLength)

bytes :: Int -> Reader ByteString
bytes count = Reader $ \packet position ->
  if position + count > BS.length packet
    then Left "record data runs past the end of the message"
    else Right (BS.take count (BS.drop position packet), position + count)

-- | A name is a run of labels, each a length byte and that many characters,
-- ending with a zero length. To save space, a name can instead end with a
-- pointer: two bytes starting with binary 11, whose other 14 bits give
-- the offset of the rest of the name earlier in the message.
name :: Reader String
name = Reader $ \packet start ->
  let size = BS.length packet
      -- resume is where reading carries on once the name is done. The first
      -- pointer sets it: reading continues after the pointer, not after where it points.
      go cursor resume jumps labels
        | cursor >= size = Left "name runs past the end of the message"
        | labelLength .&. 0xC0 == 0xC0 =
            if cursor + 1 >= size
              then Left "name runs past the end of the message"
              else
                if jumps + 1 > (64 :: Int)
                  then Left "compression pointers go round in a loop"
                  else go target (Just (fromMaybe (cursor + 2) resume)) (jumps + 1) labels
        | labelLength == 0 = Right (intercalate "." (reverse labels), fromMaybe (cursor + 1) resume)
        | cursor + 1 + labelLength > size = Left "label runs past the end of the message"
        | otherwise = go (cursor + 1 + labelLength) resume jumps (label : labels)
        where
          labelLength = fromIntegral (BS.index packet cursor) :: Int
          target = (labelLength .&. 0x3F) `shiftL` 8 .|. fromIntegral (BS.index packet (cursor + 1))
          label = BC.unpack (BS.take labelLength (BS.drop (cursor + 1) packet))
   in go start Nothing 0 []

-- | Writes the message out without compressing names. The tester doesn't need it, and the answers stay small.
-- Fails if a name has a label that can't be written.
toBytes :: Message -> Either String ByteString
toBytes (Message header questions answers authorities additionals) = do
  questionBytes <- traverse question questions
  recordBytes <- traverse record (answers ++ authorities ++ additionals)
  pure . BL.toStrict . toLazyByteString $
    word16BE (hId header)
      <> word16BE (flags header)
      <> count questions
      <> count answers
      <> count authorities
      <> count additionals
      <> mconcat questionBytes
      <> mconcat recordBytes
  where
    count :: [a] -> Builder
    count = word16BE . fromIntegral . length

    question (Question qn qt qc) = do
      encoded <- writeName qn
      pure (encoded <> word16BE qt <> word16BE qc)

    record (ResourceRecord rn rt rc ttl rdata) = do
      encoded <- writeName rn
      pure $
        encoded
          <> word16BE rt
          <> word16BE rc
          <> word32BE ttl
          <> word16BE (fromIntegral (BS.length rdata))
          <> byteString rdata

flags :: Header -> Word16
flags header =
  bitIf (hResponse header) 0x8000
    .|. (fromIntegral (hOpcode header) .&. 0xF) `shiftL` 11
    .|. bitIf (hAuthoritative header) 0x0400
    .|. bitIf (hTruncated header) 0x0200
    .|. bitIf (hRecursionDesired header) 0x0100
    .|. bitIf (hRecursionAvailable header) 0x0080
    .|. fromIntegral (hResponseCode header) .&. 0xF
  where
    bitIf set value = if set then value else 0

writeName :: String -> Either String Builder
writeName text = do
  labels <- traverse writeLabel (if null text then [] else splitLabels text)
  pure (mconcat labels <> word8 0) -- the root: an empty label ends every name
  where
    writeLabel label
      | null label || length label > 63 = Left ("bad label in " ++ text)
      | otherwise = Right (word8 (fromIntegral (length label)) <> string8 label)

-- | Splits a name at its dots. Like Java's String.split, which the original
-- used, empty labels at the end are dropped rather than rejected.
splitLabels :: String -> [String]
splitLabels = dropWhileEnd null . go
  where
    go text = case break (== '.') text of
      (label, []) -> [label]
      (label, _ : rest) -> label : go rest
