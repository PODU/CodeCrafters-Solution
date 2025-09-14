-- | An HTTP response, built up and then written out in one go.
module Response
  ( Response (..)
  , response
  , text
  , withHeader
  , withBody
  , gzip
  , hasBody
  , writeTo
  ) where

import qualified Codec.Compression.GZip as GZip
import Data.ByteString (ByteString)
import qualified Data.ByteString as BS
import qualified Data.ByteString.Char8 as BC
import qualified Data.ByteString.Lazy as BL
import Data.Maybe (fromMaybe)
import Network.Socket (Socket)
import Network.Socket.ByteString (sendAll)

-- | The fields are strict, so evaluating a response builds its whole body.
data Response = Response
  { resStatus :: !Int
  , resHeaders :: ![(String, String)]
  , resBody :: !ByteString
  }

reasons :: [(Int, String)]
reasons =
  [ (200, "OK")
  , (201, "Created")
  , (400, "Bad Request")
  , (403, "Forbidden")
  , (404, "Not Found")
  , (405, "Method Not Allowed")
  , (413, "Content Too Large")
  , (431, "Request Header Fields Too Large")
  , (500, "Internal Server Error")
  , (501, "Not Implemented")
  , (505, "HTTP Version Not Supported")
  ]

response :: Int -> Response
response status = Response status [] BS.empty

-- | A 200 with the text as a text/plain body. The text comes from the request, which is
-- read as ISO-8859-1 (one char per byte), so BC.pack sends back exactly the bytes the
-- client sent. UTF-8 here would turn each non-ASCII byte into two.
text :: String -> Response
text content = withBody "text/plain" (BC.pack content) (response 200)

-- | Sets a header. A header that's already there gets the new value but keeps its place.
withHeader :: String -> String -> Response -> Response
withHeader name value res = res {resHeaders = replace (resHeaders res)}
  where
    replace [] = [(name, value)]
    replace ((existing, old) : rest)
      | existing == name = (existing, value) : rest
      | otherwise = (existing, old) : replace rest

withBody :: String -> ByteString -> Response -> Response
withBody contentType content res = (withHeader "Content-Type" contentType res) {resBody = content}

-- | Compresses the body with gzip. Content-Length, added when writing, then gives the compressed size.
gzip :: Response -> Response
gzip res = (withHeader "Content-Encoding" "gzip" res) {resBody = compressed}
  where
    compressed = BL.toStrict (GZip.compress (BL.fromStrict (resBody res)))

hasBody :: Response -> Bool
hasBody = not . BS.null . resBody

-- | A response to HEAD gets the same headers as GET would, but no body.
writeTo :: Socket -> Bool -> Response -> IO ()
writeTo sock includeBody res = sendAll sock (BC.pack headLines <> (if includeBody then resBody res else BS.empty))
  where
    status = resStatus res
    headLines =
      "HTTP/1.1 " ++ show status ++ " " ++ fromMaybe "Unknown" (lookup status reasons) ++ "\r\n"
        ++ concatMap (\(name, value) -> name ++ ": " ++ value ++ "\r\n") (resHeaders res)
        -- Content-Length is always sent, even when it's 0. Without it, a client on a
        -- kept-alive connection can't tell where this response ends and the next begins.
        ++ "Content-Length: " ++ show (BS.length (resBody res)) ++ "\r\n"
        ++ "\r\n"
