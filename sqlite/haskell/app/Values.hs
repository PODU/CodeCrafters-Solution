-- | Column values, and comparing and printing them.
module Values
  ( Value (..)
  , compareValues
  , compareLoosely
  , readNumber
  , readDouble
  , format
  ) where

import Data.Bits ((.&.))
import Data.ByteString (ByteString)
import Data.Char (isDigit)
import Data.Int (Int64)
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import qualified Data.Text as T
import Data.Text.Encoding (decodeUtf8With)
import Data.Text.Encoding.Error (lenientDecode)
import GHC.Float (castDoubleToWord64, castWord64ToDouble)
import Text.Read (readMaybe)

-- | SQLite's five storage classes.
data Value
  = Null
  | Integer !Int64
  | Real !Double
  | Text !Text
  | Blob !ByteString
  deriving (Show)

-- | SQLite's sort order: NULL, then numbers, then text, then blobs. Text
-- compares byte by byte as UTF-8, which is the default BINARY collation.
-- Comparing Text compares code points, which comes out the same.
compareValues :: Value -> Value -> Ordering
compareValues a b = case (a, b) of
  (Null, Null) -> EQ
  (Integer x, Integer y) -> compare x y
  (Text x, Text y) -> compare x y
  (Blob x, Blob y) -> compare x y
  _
    | sortClass a /= sortClass b -> compare (sortClass a) (sortClass b)
    | otherwise -> compare (asDouble a) (asDouble b)
  where
    sortClass :: Value -> Int
    sortClass value = case value of
      Null -> 0
      Integer _ -> 1
      Real _ -> 1
      Text _ -> 2
      Blob _ -> 3

    asDouble (Integer x) = fromIntegral x
    asDouble (Real x) = x
    asDouble _ = 0 -- only numbers get here

-- | Comparison for WHERE. Like SQLite comparing a text column with a number,
-- text that looks like a number is compared as one.
compareLoosely :: Value -> Value -> Ordering
compareLoosely a b = case (a, b) of
  (Text text, _) | isNumber b -> compareValues (fromMaybe a (asNumber text)) b
  (_, Text text) | isNumber a -> compareValues a (fromMaybe b (asNumber text))
  _ -> compareValues a b
  where
    isNumber (Integer _) = True
    isNumber (Real _) = True
    isNumber _ = False

    asNumber = readNumber . T.unpack . T.strip

-- | A whole number if the text is one that fits in 64 bits, otherwise a real, like "1.5" or "2e10".
readNumber :: String -> Maybe Value
readNumber text = case readInteger text of
  Just n -> Just (Integer n)
  Nothing -> Real <$> readDouble text
  where
    readInteger s
      | null digits || not (all isDigit digits) = Nothing
      | value < toInteger (minBound :: Int64) || value > toInteger (maxBound :: Int64) = Nothing
      | otherwise = Just (fromInteger value)
      where
        (negative, digits) = sign s
        value = (if negative then negate else id) (read digits :: Integer)

-- | A decimal like "-2.5", ".5", "5." or "1e10". Haskell's own read wants
-- digits on both sides of the dot and no "+", so the text is tidied up first.
readDouble :: String -> Maybe Double
readDouble text = do
  let (negative, unsigned) = sign text
      (whole, afterWhole) = span isDigit unsigned
      (fraction, afterFraction) = case afterWhole of
        '.' : more -> span isDigit more
        _ -> ("", afterWhole)
  exponent' <- case afterFraction of
    [] -> Just ""
    e : more | e `elem` "eE" -> case sign more of
      (expNegative, digits@(_ : _)) | all isDigit digits -> Just ("e" ++ (if expNegative then "-" else "") ++ digits)
      _ -> Nothing
    _ -> Nothing
  if null whole && null fraction
    then Nothing
    else do
      value <- readMaybe (orZero whole ++ "." ++ orZero fraction ++ exponent')
      pure (if negative then negate value else value)
  where
    orZero digits = if null digits then "0" else digits

sign :: String -> (Bool, String)
sign ('-' : rest) = (True, rest)
sign ('+' : rest) = (False, rest)
sign s = (False, s)

-- | Formats a value the way the sqlite3 shell prints it: NULL as nothing at all.
format :: Value -> Text
format value = case value of
  Null -> T.empty
  Integer n -> T.pack (show n)
  Real d -> T.pack (formatReal d)
  Text t -> t
  Blob b -> decodeUtf8With lenientDecode b

-- | Like SQLite's "%!.15g": 15 significant digits, in plain notation unless
-- the exponent is below -4 or above 14, and always with a digit after the
-- point, as in 371.0 or 1.0e+20.
formatReal :: Double -> String
formatReal d
  | isNaN d = "" -- SQLite never stores a NaN; it stores NULL instead
  | isInfinite d = if d > 0 then "Inf" else "-Inf"
  | d == 0 = "0.0"
  | e < -4 || e >= 15 = signPart ++ take 1 digits ++ "." ++ orZero (drop 1 digits) ++ "e" ++ expSign ++ pad2 (show (abs e))
  | e >= 0 =
      let padded = digits ++ replicate (e + 1 - length digits) '0'
       in signPart ++ take (e + 1) padded ++ "." ++ orZero (drop (e + 1) padded)
  | otherwise = signPart ++ "0." ++ replicate (negate e - 1) '0' ++ digits
  where
    (digits, pointAt) = decimalDigits (abs d)
    e = pointAt - 1 -- the power of ten of the first digit
    signPart = if d < 0 then "-" else ""
    expSign = if e >= 0 then "+" else "-"
    orZero s = if null s then "0" else s
    pad2 s = replicate (2 - length s) '0' ++ s

-- | The first 15 significant digits of a positive number, rounded, without
-- trailing zeros, and how many digits come before the decimal point.
--
-- This follows sqlite3FpDecode in SQLite's util.c step for step, rather
-- than rounding exactly, because SQLite's own result sometimes differs in
-- the last digit. It scales the number into 18 or 19 digits using
-- double-double arithmetic, then rounds half up at the 15th.
decimalDigits :: Double -> (String, Int)
decimalDigits r = (reverse (dropWhile (== '0') (reverse rounded)), pointAt)
  where
    (hi, lo, power) = scale r
    whole = if lo < 0 then truncate hi - truncate (negate lo) else truncate hi + truncate lo :: Integer
    raw = show whole
    (rounded, pointAt)
      | length raw > 15 =
          let first = read (take 15 raw) + (if raw !! 15 >= '5' then 1 else 0) :: Integer
              shown = show first
           in (shown, length raw + power + (length shown - 15))
      | otherwise = (raw, length raw + power)

-- | Multiplies by powers of ten until the number is between about 9.2e17 and 9.2e18.
-- The result is hi + lo times 10^power.
scale :: Double -> (Double, Double, Int)
scale r
  | r > 9.223372036854774784e+18 = down (r, 0, 0)
  | otherwise = up (r, 0, 0)
  where
    down = while (> 9.223372036854774784e+18) 1 1.0e-01 (-5.5511151231257827021e-18)
      . while (> 9.223372036854774784e+28) 10 1.0e-10 (-3.6432197315497741579e-27)
      . while (> 9.223372036854774784e+118) 100 1.0e-100 (-1.99918998026028836196e-117)
    up = while (< 9.22337203685477478e+17) (-1) 1.0e+01 0
      . while (< 9.223372036854774784e+07) (-10) 1.0e+10 0
      . while (< 9.223372036854774784e-83) (-100) 1.0e+100 (-1.5902891109759918046e+83)
    while test step y yy (hi, lo, power)
      | test hi = let (hi', lo') = dekkerMul (hi, lo) y yy in while test step y yy (hi', lo', power + step)
      | otherwise = (hi, lo, power)

-- | Multiplies the double-double (x, xx) by (y, yy), keeping about 106 bits.
dekkerMul :: (Double, Double) -> Double -> Double -> (Double, Double)
dekkerMul (x, xx) y yy = (hi, (c - hi) + cc')
  where
    split v = castWord64ToDouble (castDoubleToWord64 v .&. 0xfffffffffc000000)
    hx = split x
    tx = x - hx
    hy = split y
    ty = y - hy
    p = hx * hy
    q = hx * ty + tx * hy
    c = p + q
    cc = p - c + q + tx * ty
    cc' = x * yy + xx * y + cc
    hi = c + cc'
