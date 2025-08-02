-- | Just enough JSON to print decoded bencode, written by hand to avoid a
-- dependency. Objects keep the key order they're given.
--
-- The output matches Gson's compact output with HTML escaping turned off,
-- which is what the Java version printed.
module Json
  ( Json (..)
  , encode
  ) where

import Data.ByteString.Builder (Builder, char7, charUtf8, integerDec, string7)
import Data.Char (ord)
import Data.List (intersperse)
import Numeric (showHex)

data Json
  = JString String
  | JNumber Integer
  | JArray [Json]
  | JObject [(String, Json)]

encode :: Json -> Builder
encode (JString text) = char7 '"' <> foldMap escape text <> char7 '"'
encode (JNumber n) = integerDec n
encode (JArray items) = char7 '[' <> commaSeparated (map encode items) <> char7 ']'
encode (JObject entries) =
  char7 '{' <> commaSeparated [encode (JString key) <> char7 ':' <> encode value | (key, value) <- entries] <> char7 '}'

commaSeparated :: [Builder] -> Builder
commaSeparated = mconcat . intersperse (char7 ',')

escape :: Char -> Builder
escape '"' = string7 "\\\""
escape '\\' = string7 "\\\\"
escape '\t' = string7 "\\t"
escape '\n' = string7 "\\n"
escape '\r' = string7 "\\r"
escape '\b' = string7 "\\b"
escape '\f' = string7 "\\f"
escape c
  -- Other control characters, plus the two line separators JavaScript can't have in a string.
  | ord c < 0x20 || c == '\x2028' || c == '\x2029' =
      let digits = showHex (ord c) ""
       in string7 ("\\u" ++ replicate (4 - length digits) '0' ++ digits)
  | otherwise = charUtf8 c
