{-# LANGUAGE OverloadedStrings #-}

-- | git clone over the "smart" HTTP protocol (https://git-scm.com/docs/http-protocol):
--
--   1. GET  <url>/info/refs?service=git-upload-pack   which branches and tags exist
--   2. POST <url>/git-upload-pack                      "I want these", and a packfile comes back
--
-- Then unpack the objects, write the refs, and check out the files.
module Clone
  ( cloneInto
  ) where

import Commits (treeOf)
import Control.Monad (forM_, when)
import qualified Data.ByteString as BS
import qualified Data.ByteString.Char8 as BC
import qualified Data.ByteString.Lazy as BL
import Data.Char (isSpace)
import Data.List (isPrefixOf, nub, stripPrefix)
import Index (writeIndex)
import Network.HTTP.Client
import Network.HTTP.Client.TLS (newTlsManager)
import Network.HTTP.Types.Header (hAccept, hContentType, hUserAgent)
import Network.HTTP.Types.Status (statusCode)
import Numeric (readHex)
import Packfile (unpackInto)
import Repository
import System.FilePath ((</>))
import System.IO (hPutStrLn, stderr)
import Text.Printf (printf)
import Trees (checkout)

userAgent :: BS.ByteString
userAgent = "git/2.0 (codecrafters-haskell)"

cloneInto :: String -> FilePath -> IO ()
cloneInto rawUrl directory = do
  let url = if "/" `isSuffixOfString` rawUrl then init rawUrl else rawUrl
  manager <- newTlsManager
  (refs, defaultBranch) <- discoverRefs manager url
  when (null refs) $ failWith "the remote repository is empty"

  let repo = openRepository directory
  initRepository repo defaultBranch
  pack <- fetchPack manager url (nub (map snd refs))
  count <- unpackInto pack repo
  hPutStrLn stderr ("Unpacked " ++ show count ++ " objects")

  -- Branches become remote-tracking refs, as in a normal clone. The default
  -- branch also gets a local branch, since it's the one we check out.
  forM_ refs $ \(name, hash) ->
    case stripPrefix "refs/heads/" name of
      Just branch -> writeRef repo ("refs/remotes/origin/" ++ branch) hash
      Nothing -> when ("refs/tags/" `isPrefixOf` name) (writeRef repo name hash)
  headHash <- maybe (failWith "the remote has no HEAD") return (lookup "HEAD" refs)
  writeRef repo ("refs/heads/" ++ defaultBranch) headHash
  BS.writeFile (gitDirectory repo </> "config") . BC.pack $
    "[core]\n\trepositoryformatversion = 0\n\tbare = false\n"
      ++ "[remote \"origin\"]\n\turl = " ++ url ++ "\n\tfetch = +refs/heads/*:refs/remotes/origin/*\n"
      ++ "[branch \"" ++ defaultBranch ++ "\"]\n\tremote = origin\n"
      ++ "\tmerge = refs/heads/" ++ defaultBranch ++ "\n"

  tree <- treeOf repo headHash
  checkedOut <- checkout repo tree directory ""
  writeIndex repo checkedOut
  where
    isSuffixOfString suffix s = reverse suffix `isPrefixOf` reverse s

-- | The refs as (name, hash) pairs in the order the server sent them, and the default branch.
discoverRefs :: Manager -> String -> IO ([(String, String)], String)
discoverRefs manager url = do
  request <- parseRequest (url ++ "/info/refs?service=git-upload-pack")
  response <-
    httpLbs
      request
        { requestHeaders = [(hUserAgent, userAgent)]
        , responseTimeout = responseTimeoutMicro (60 * 1000000)
        }
      manager
  let status = statusCode (responseStatus response)
  when (status /= 200) $ failWith ("couldn't list refs: HTTP " ++ show status)

  -- The body is pkt-lines: "<sha> <ref>". The first ref line also carries the
  -- server's capabilities after a NUL, including which branch HEAD points to.
  (refs, defaultBranch) <- go (BL.toStrict (responseBody response)) [] "main"
  let withHead = case (lookup "HEAD" refs, lookup ("refs/heads/" ++ defaultBranch) refs) of
        (Nothing, Just hash) -> refs ++ [("HEAD", hash)]
        _ -> refs
  return (withHead, defaultBranch)
  where
    go :: BS.ByteString -> [(String, String)] -> String -> IO ([(String, String)], String)
    go bytes refs branch
      | BS.length bytes < 4 = return (reverse refs, branch)
      | otherwise = do
          (packet, rest) <- nextPacket bytes
          case packet of
            Nothing -> go rest refs branch -- flush packets separate the service banner from the refs
            Just line -> do
              let text = BC.dropWhileEnd isSpace line
                  (refPart, capabilities) = BS.break (== 0) text
                  branch' = foldr pickBranch branch (BC.words (BS.drop 1 capabilities))
                  (hash, name) = BC.break (== ' ') refPart
                  refName = BC.unpack (BS.drop 1 name)
              if "#" `BS.isPrefixOf` text
                then go rest refs branch
                else
                  if not (BS.null name) && not ("^{}" `BS.isSuffixOf` name)
                    then go rest ((refName, BC.unpack hash) : refs) branch'
                    else go rest refs branch'
    pickBranch capability current =
      maybe current BC.unpack (BS.stripPrefix "symref=HEAD:refs/heads/" capability)

-- | Asks for the given commits and everything they reference. No side-band, so the pack follows the NAK as-is.
fetchPack :: Manager -> String -> [String] -> IO BS.ByteString
fetchPack manager url wants = do
  let wantLines =
        zipWith
          -- ofs-delta lets the server use the smaller kind of delta. We can read both.
          (\i want -> packetLine ("want " ++ want ++ (if i == (0 :: Int) then " ofs-delta" else "") ++ "\n"))
          [0 ..]
          wants
      body = BS.concat (wantLines ++ ["0000", packetLine "done\n"])
  request <- parseRequest (url ++ "/git-upload-pack")
  response <-
    httpLbs
      request
        { method = "POST"
        , requestHeaders =
            [ (hUserAgent, userAgent)
            , (hContentType, "application/x-git-upload-pack-request")
            , (hAccept, "application/x-git-upload-pack-result")
            ]
        , requestBody = RequestBodyBS body
        , responseTimeout = responseTimeoutMicro (5 * 60 * 1000000)
        }
      manager
  let status = statusCode (responseStatus response)
  when (status /= 200) $ failWith ("couldn't fetch objects: HTTP " ++ show status)
  afterNak (BL.toStrict (responseBody response))
  where
    -- The server says NAK (we have no objects in common), and the raw pack follows.
    afterNak bytes
      | BS.length bytes < 4 = failWith "the server's answer has no packfile in it"
      | otherwise = do
          (packet, rest) <- nextPacket bytes
          case packet of
            Just line | "NAK" `BS.isPrefixOf` line -> return rest
            _ -> afterNak rest

-- | Git's pkt-line framing: four hex digits giving the length (including those
-- four digits), then the data. "0000" is a flush packet, returned as Nothing.
nextPacket :: BS.ByteString -> IO (Maybe BS.ByteString, BS.ByteString)
nextPacket bytes =
  case readHex (BC.unpack (BS.take 4 bytes)) :: [(Int, String)] of
    [(0, "")] -> return (Nothing, BS.drop 4 bytes)
    [(len, "")]
      | len >= 4 && len <= BS.length bytes -> return (Just (BS.take (len - 4) (BS.drop 4 bytes)), BS.drop len bytes)
    _ -> failWith "malformed pkt-line"

packetLine :: String -> BS.ByteString
packetLine line = BC.pack (printf "%04x" (length line + 4)) <> BC.pack line
