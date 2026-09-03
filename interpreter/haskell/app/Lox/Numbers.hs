-- | Lox has a single number type, a Double, but prints it three different ways
-- depending on where it shows up.
module Lox.Numbers
  ( literal
  , plain
  , compact
  ) where

import Data.Char (intToDigit)
import Numeric (floatToDigits)

-- | For tokens and syntax trees: like C's printf("%.6f") (the exact binary value
-- rounded half-to-even to six decimals), trailing zeros trimmed, always at least
-- one digit after the point. 42 is "42.0".
literal :: Double -> String
literal x
  | isNaN x || isInfinite x = special x
  | otherwise = sign ++ show whole ++ "." ++ (if null trimmed then "0" else trimmed)
  where
    scaled = round (toRational x * 1000000) :: Integer
    sign = if scaled < 0 then "-" else ""
    (whole, fraction) = abs scaled `quotRem` 1000000
    fractionDigits = let s = show fraction in replicate (6 - length s) '0' ++ s
    trimmed = reverse (dropWhile (== '0') (reverse fractionDigits))

-- | For print: the shortest digits that read back as the same Double, never in
-- exponent form. 42 is "42", 1e21 is "1000000000000000000000".
plain :: Double -> String
plain x
  | isNaN x || isInfinite x = special x
  | x == 0 = if isNegativeZero x then "-0" else "0"
  | otherwise = signOf x ++ positional digits e
  where
    (digits, e) = shortest x

-- | For the result of the evaluate command (Go's %v): the same shortest digits,
-- but in exponent form when the decimal exponent is below -4 or at least 6,
-- as in 1e+06 or 1e-05.
compact :: Double -> String
compact x
  | isNaN x || isInfinite x || x == 0 = plain x
  | exponent10 < -4 || exponent10 >= 6 =
      signOf x ++ mantissa ++ "e" ++ (if exponent10 < 0 then "-" else "+") ++ power
  | otherwise = plain x
  where
    (digits, e) = shortest x
    exponent10 = e - 1
    mantissa = case digits of
      (d : rest@(_ : _)) -> d : '.' : rest
      _ -> digits
    power = let s = show (abs exponent10) in if length s < 2 then '0' : s else s

-- | Shortest round-trip decimal digits of |x| (x finite, non-zero) and the
-- exponent e such that |x| = 0.d1d2d3... * 10^e.
shortest :: Double -> (String, Int)
shortest x =
  let (ds, e) = floatToDigits 10 (abs x)
   in (map intToDigit ds, e)

-- | Places the decimal point into a digit string, padding with zeros as needed.
positional :: String -> Int -> String
positional digits e
  | e <= 0 = "0." ++ replicate (negate e) '0' ++ digits
  | e >= n = digits ++ replicate (e - n) '0'
  | otherwise = take e digits ++ "." ++ drop e digits
  where
    n = length digits

signOf :: Double -> String
signOf x = if x < 0 then "-" else ""

special :: Double -> String
special x
  | isNaN x = "NaN"
  | x > 0 = "+Inf"
  | otherwise = "-Inf"
