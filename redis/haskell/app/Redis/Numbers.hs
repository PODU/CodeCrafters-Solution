{-# LANGUAGE OverloadedStrings #-}

-- | Parsing and printing numbers the way the Java reference (and Redis) does.
module Redis.Numbers
  ( parseLong
  , parseInt32
  , parseDouble
  , longArg
  , intArg
  , formatNumber
  , showFixed
  ) where

import Control.Exception (throwIO)
import Data.ByteString (ByteString)
import qualified Data.ByteString as BS
import qualified Data.ByteString.Char8 as BC
import Data.Char (isDigit)
import Data.Int (Int32, Int64)
import Data.Ratio ((%))
import Numeric (floatToDigits)
import Redis.Types (CommandError (..))

-- | Optional sign, then at least one digit (Java's Long.parseLong).
parseInteger :: ByteString -> Maybe Integer
parseInteger s = case BC.uncons s of
  Just ('-', r) -> negate <$> digits r
  Just ('+', r) -> digits r
  _ -> digits s
  where
    digits d
      | not (BS.null d) && BC.all isDigit d =
          Just (BS.foldl' (\a w -> a * 10 + fromIntegral (w - 48)) 0 d)
      | otherwise = Nothing

parseLong :: ByteString -> Maybe Int64
parseLong s = do
  n <- parseInteger s
  if n >= toInteger (minBound :: Int64) && n <= toInteger (maxBound :: Int64)
    then Just (fromInteger n)
    else Nothing

parseInt32 :: ByteString -> Maybe Int
parseInt32 s = do
  n <- parseInteger s
  if n >= toInteger (minBound :: Int32) && n <= toInteger (maxBound :: Int32)
    then Just (fromInteger n)
    else Nothing

-- | A 64-bit integer argument, or "value is not an integer".
longArg :: ByteString -> IO Int64
longArg = maybe (throwIO NotInteger) pure . parseLong

-- | A 32-bit integer argument, or "value is not an integer".
intArg :: ByteString -> IO Int
intArg = maybe (throwIO NotInteger) pure . parseInt32

-- | Roughly Java's Double.parseDouble: surrounding whitespace, a sign,
-- "Infinity"/"NaN", digits with an optional point and exponent, and an
-- optional f/d suffix. Correctly rounded via Rational.
parseDouble :: ByteString -> Maybe Double
parseDouble raw = case BC.unpack (BS.dropWhileEnd (<= 32) (BS.dropWhile (<= 32) raw)) of
  ('-' : r) -> negate <$> unsigned r
  ('+' : r) -> unsigned r
  s -> unsigned s
  where
    unsigned :: String -> Maybe Double
    unsigned "Infinity" = Just (1 / 0)
    unsigned "NaN" = Just (0 / 0)
    unsigned str =
      let (intPart, r1) = span isDigit str
          (fracPart, r2) = case r1 of
            ('.' : r) -> span isDigit r
            _ -> ("", r1)
          (expo, r3) = case r2 of
            (c : r) | c == 'e' || c == 'E' -> parseExp r
            _ -> (Just 0, r2)
          r4 = case r3 of
            [c] | c `elem` ("fFdD" :: String) -> ""
            _ -> r3
       in if null intPart && null fracPart
            then Nothing
            else case (expo, r4) of
              (Just e, "") -> Just (build (intPart ++ fracPart) (e - toInteger (length fracPart)))
              _ -> Nothing

    parseExp :: String -> (Maybe Integer, String)
    parseExp r =
      let (sign, r') = case r of
            ('-' : x) -> (-1, x)
            ('+' : x) -> (1, x)
            _ -> (1, r)
          (ds, rest) = span isDigit r'
       in if null ds then (Nothing, rest) else (Just (sign * read ds), rest)

    build :: String -> Integer -> Double
    build ds e =
      let mantissa = read ds :: Integer
          magnitude = toInteger (length (show mantissa)) + e
       in if mantissa == 0
            then 0
            else
              if magnitude > 400
                then 1 / 0
                else
                  if magnitude < -400
                    then 0
                    else
                      if e >= 0
                        then fromRational (fromInteger (mantissa * 10 ^ e))
                        else fromRational (mantissa % (10 ^ negate e))

-- | No exponent, no trailing ".0", and just enough digits to read back the
-- same number. Geo scores like 3663832614298053 come out whole.
formatNumber :: Double -> ByteString
formatNumber x
  | isNaN x = "nan"
  | isInfinite x = if x > 0 then "inf" else "-inf"
  | x == fromInteger rounded && abs x < 1e17 = BC.pack (show rounded)
  | otherwise = BC.pack ((if x < 0 then "-" else "") ++ plain (floatToDigits 10 (abs x)))
  where
    rounded = round x :: Integer
    plain (ds, e)
      | e <= 0 = "0." ++ replicate (negate e) '0' ++ digitsOf ds
      | e >= length ds = digitsOf ds ++ replicate (e - length ds) '0'
      | otherwise = let (a, b) = splitAt e ds in digitsOf a ++ "." ++ digitsOf b
    digitsOf = concatMap show

-- | Like Java's String.format("%.Nf"): rounds the shortest decimal form half-up.
showFixed :: Int -> Double -> ByteString
showFixed prec x
  | isNaN x = "NaN"
  | isInfinite x = if x > 0 then "Infinity" else "-Infinity"
  | otherwise = BC.pack (sign ++ intStr ++ (if prec > 0 then "." ++ fracStr else ""))
  where
    sign = if x < 0 || isNegativeZero x then "-" else ""
    (ds, e) = floatToDigits 10 (abs x)
    dInt = foldl (\a d -> a * 10 + toInteger d) 0 ds :: Integer
    shift = e - length ds + prec
    scaled
      | shift >= 0 = dInt * 10 ^ shift
      | otherwise =
          let divisor = 10 ^ negate shift
              (q, r) = dInt `quotRem` divisor
           in if r * 2 >= divisor then q + 1 else q
    s = show scaled
    padded = replicate (prec + 1 - length s) '0' ++ s
    (intStr, fracStr) = splitAt (length padded - prec) padded
