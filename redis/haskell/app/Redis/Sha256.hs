-- | SHA-256 (FIPS 180-4), since none of our dependencies provide it.
-- Only used for passwords, so plain lists are fast enough.
module Redis.Sha256 (sha256, sha256Hex) where

import Data.Bits (complement, rotateR, shiftL, shiftR, xor, (.&.), (.|.))
import Data.ByteString (ByteString)
import qualified Data.ByteString as BS
import qualified Data.ByteString.Char8 as BC
import Data.List (foldl', zipWith4)
import Data.Word (Word32, Word64, Word8)
import Numeric (showHex)

data H = H !Word32 !Word32 !Word32 !Word32 !Word32 !Word32 !Word32 !Word32

initial :: H
initial =
  H 0x6a09e667 0xbb67ae85 0x3c6ef372 0xa54ff53a 0x510e527f 0x9b05688c 0x1f83d9ab 0x5be0cd19

roundConstants :: [Word32]
roundConstants =
  [ 0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5
  , 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174
  , 0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da
  , 0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967
  , 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85
  , 0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070
  , 0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3
  , 0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2
  ]

-- | The 32-byte digest.
sha256 :: ByteString -> ByteString
sha256 msg = BS.pack (concatMap be32 [a, b, c, d, e, f, g, h])
  where
    H a b c d e f g h = foldl' compress initial (blocks padded)
    len = BS.length msg
    bitLen = fromIntegral len * 8 :: Word64
    padLen = (55 - len) `mod` 64
    padded =
      BS.concat
        [ msg
        , BS.singleton 0x80
        , BS.replicate padLen 0
        , BS.pack [fromIntegral (bitLen `shiftR` (8 * i)) | i <- [7, 6 .. 0]]
        ]
    blocks bs
      | BS.null bs = []
      | otherwise = let (x, y) = BS.splitAt 64 bs in x : blocks y

-- | Lowercase hex, like Java's HexFormat.
sha256Hex :: ByteString -> ByteString
sha256Hex = BC.pack . concatMap hex2 . BS.unpack . sha256
  where
    hex2 :: Word8 -> String
    hex2 w = let s = showHex w "" in if length s < 2 then '0' : s else s

be32 :: Word32 -> [Word8]
be32 w = [fromIntegral (w `shiftR` 24), fromIntegral (w `shiftR` 16), fromIntegral (w `shiftR` 8), fromIntegral w]

compress :: H -> ByteString -> H
compress hs@(H h0 h1 h2 h3 h4 h5 h6 h7) block =
  let H a b c d e f g h = foldl' step hs (zip roundConstants (take 64 schedule))
   in H (h0 + a) (h1 + b) (h2 + c) (h3 + d) (h4 + e) (h5 + f) (h6 + g) (h7 + h)
  where
    word :: Int -> Word32
    word i = foldl' (\acc j -> (acc `shiftL` 8) .|. fromIntegral (BS.index block (4 * i + j))) 0 [0 .. 3]
    firstSixteen = map word [0 .. 15]
    schedule :: [Word32]
    schedule =
      firstSixteen
        ++ zipWith4
          (\w2 w7 w15 w16 -> sigma1 w2 + w7 + sigma0 w15 + w16)
          (drop 14 schedule)
          (drop 9 schedule)
          (drop 1 schedule)
          schedule
    sigma0 x = rotateR x 7 `xor` rotateR x 18 `xor` shiftR x 3
    sigma1 x = rotateR x 17 `xor` rotateR x 19 `xor` shiftR x 10
    bigSigma0 x = rotateR x 2 `xor` rotateR x 13 `xor` rotateR x 22
    bigSigma1 x = rotateR x 6 `xor` rotateR x 11 `xor` rotateR x 25
    step (H a b c d e f g h) (k, w) =
      let t1 = h + bigSigma1 e + ((e .&. f) `xor` (complement e .&. g)) + k + w
          t2 = bigSigma0 a + ((a .&. b) `xor` (a .&. c) `xor` (b .&. c))
       in H (t1 + t2) a b c (d + t1) e f g
