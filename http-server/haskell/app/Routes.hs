-- | The endpoints:
--
-- >  GET  /                  200, empty
-- >  GET  /echo/{text}       the text back, as text/plain
-- >  GET  /user-agent        the User-Agent header back
-- >  GET  /files/{name}      a file from the --directory
-- >  POST /files/{name}      saves the body as a file in the --directory
--
-- HEAD works wherever GET does.
module Routes
  ( Routes
  , newRoutes
  , handleRequest
  , acceptsGzip
  ) where

import Control.Exception (catch, throwIO)
import Control.Monad (guard)
import Data.ByteString (ByteString)
import qualified Data.ByteString as BS
import Data.Char (digitToInt, isDigit, isHexDigit, ord)
import Data.List (dropWhileEnd, isPrefixOf, stripPrefix)
import Data.Maybe (fromMaybe)
import qualified GHC.Foreign
import GHC.IO.Encoding (mkTextEncoding)
import Request
import Response
import System.Directory (createDirectoryIfMissing, doesDirectoryExist, doesFileExist, makeAbsolute)
import System.FilePath (isAbsolute, joinPath, splitDirectories, takeDirectory, (</>))
import System.IO.Error (isDoesNotExistError)

-- | The --directory, absolute and normalized, as a list of names. Nothing when --directory wasn't given.
newtype Routes = Routes (Maybe [FilePath])

newRoutes :: Maybe FilePath -> IO Routes
newRoutes Nothing = pure (Routes Nothing)
newRoutes (Just directory) = Routes . Just . normalizePath <$> makeAbsolute directory

handleRequest :: Routes -> Request -> IO Response
handleRequest (Routes directory) request
  | target == "/" = pure (getOnly (response 200))
  | Just echoed <- stripPrefix "/echo/" target = pure (getOnly (text echoed))
  | target == "/user-agent" = pure (getOnly (text (fromMaybe "" (header "User-Agent" request))))
  | Just name <- stripPrefix "/files/" target
  , Just dir <- directory =
      case method of
        "GET" -> serveFile dir name
        "POST" -> saveFile dir name (reqBody request)
        _ -> pure (notAllowed "GET, HEAD, POST")
  | otherwise = pure (response 404)
  where
    target = path request
    method = if reqMethod request == "HEAD" then "GET" else reqMethod request
    getOnly res = if method == "GET" then res else notAllowed "GET, HEAD"

serveFile :: [FilePath] -> String -> IO Response
serveFile dir name = do
  resolved <- resolve dir name
  case resolved of
    Nothing -> pure (response 404)
    Just file -> do
      isFile <- doesFileExist file
      if isFile
        then (ok <$> BS.readFile file) `catch` deletedJustNow
        else pure (response 404)
  where
    ok content = withBody "application/octet-stream" content (response 200)
    deletedJustNow err
      | isDoesNotExistError err = pure (response 404)
      | otherwise = throwIO err

saveFile :: [FilePath] -> String -> ByteString -> IO Response
saveFile dir name content = do
  resolved <- resolve dir name
  isDirectory <- maybe (pure False) doesDirectoryExist resolved
  case resolved of
    Just file | not isDirectory -> do
      createDirectoryIfMissing True (takeDirectory file)
      BS.writeFile file content
      pure (response 201)
    _ -> pure (response 403)

-- | Maps a name from the URL to a file in the directory. Returns Nothing for
-- names that would escape it, like "../../etc/passwd".
resolve :: [FilePath] -> String -> IO (Maybe FilePath)
resolve dir name = do
  decoded <- percentDecode name
  pure $ do
    relative <- decoded
    guard (not (null relative) && '\0' `notElem` relative)
    let names = normalizePath (joinPath dir </> relative)
    guard (dir `isPrefixOf` names && names /= dir)
    Just (joinPath names)

-- | Resolves "." and ".." by name alone, like java.nio's Path.normalize, and
-- splits the result into its names. ".." can't climb above the root.
normalizePath :: FilePath -> [FilePath]
normalizePath = reverse . foldl step [] . splitDirectories
  where
    step names "." = names
    step (parent : names) ".." | parent /= ".." && not (isAbsolute parent) = names
    step names@[root] ".." | isAbsolute root = names
    step names next = next : names

-- | Turns %2F and friends back into characters. Returns Nothing if an escape is broken.
-- Names without escapes go through the UTF-8 decode too, or a raw "é" would become "Ã©".
percentDecode :: String -> IO (Maybe String)
percentDecode encoded = traverse decodeUtf8 (octets encoded)
  where
    octets ('%' : high : low : rest)
      | isHexDigit high && isHexDigit low = (fromIntegral (digitToInt high * 16 + digitToInt low) :) <$> octets rest
    octets ('%' : _) = Nothing
    octets (c : rest) = (fromIntegral (ord c) :) <$> octets rest
    octets [] = Just []

    -- Like Java, malformed UTF-8 turns into U+FFFD instead of failing.
    decodeUtf8 bytes = do
      utf8 <- mkTextEncoding "UTF-8//TRANSLIT"
      BS.useAsCStringLen (BS.pack bytes) (GHC.Foreign.peekCStringLen utf8)

notAllowed :: String -> Response
notAllowed allowed = withHeader "Allow" allowed (response 405)

-- | Picks gzip if the client's Accept-Encoding lists it, like "deflate, gzip;q=0.8".
-- A q of 0 means "not this one".
acceptsGzip :: Request -> Bool
acceptsGzip request = maybe False (firstGzip . splitOn ',') (header "Accept-Encoding" request)
  where
    firstGzip (entry : rest) = case splitOn ';' entry of
      coding : parameters | lower (strip coding) == "gzip" -> quality parameters
      _ -> firstGzip rest
    firstGzip [] = False

    quality parameters = case [drop 2 p | p <- map (lower . strip) parameters, "q=" `isPrefixOf` p] of
      q : _ -> maybe False (> 0) (parseDouble q)
      [] -> True

-- | Parses a decimal number the way Java's Double.parseDouble does, for the
-- forms a lower-cased q value can take: "1", "0.5", ".5", "5e-1", "1.0d".
parseDouble :: String -> Maybe Double
parseDouble raw = case dropWhileEnd (<= ' ') (dropWhile (<= ' ') raw) of
  '-' : rest -> negate <$> unsigned rest
  '+' : rest -> unsigned rest
  number -> unsigned number
  where
    unsigned number = do
      let (whole, afterWhole) = span isDigit number
          (fraction, afterFraction) = case afterWhole of
            '.' : more -> span isDigit more
            _ -> ("", afterWhole)
      guard (not (null whole && null fraction))
      (exponent', suffix) <- case afterFraction of
        'e' : more -> do
          let (sign, digits) = case more of
                '-' : ds -> ("-", ds)
                '+' : ds -> ("", ds)
                _ -> ("", more)
              (exponentDigits, afterExponent) = span isDigit digits
          guard (not (null exponentDigits))
          Just ("e" ++ sign ++ exponentDigits, afterExponent)
        _ -> Just ("", afterFraction)
      guard (suffix `elem` ["", "d", "f"])
      Just (read (orZero whole ++ "." ++ orZero fraction ++ exponent'))
    orZero digits = if null digits then "0" else digits
