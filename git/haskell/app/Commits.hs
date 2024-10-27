{-# LANGUAGE OverloadedStrings #-}

-- | Commit objects are plain text: headers, a blank line, then the message.
module Commits
  ( commitTree
  , treeOf
  ) where

import qualified Data.ByteString as BS
import qualified Data.ByteString.Char8 as BC
import Data.Char (isSpace)
import Data.Time.Clock.POSIX (getPOSIXTime)
import Data.Time.LocalTime (getCurrentTimeZone, timeZoneMinutes)
import Repository
import Text.Printf (printf)

author :: BS.ByteString
author = "CodeCrafters Haskell <haskell@codecrafters.io>"

commitTree :: Repository -> String -> [String] -> BS.ByteString -> IO String
commitTree repo tree parents message = do
  when' <- timestamp
  let headers =
        ["tree " <> BC.pack tree]
          ++ map (("parent " <>) . BC.pack) parents
          ++ [ "author " <> author <> " " <> when'
             , "committer " <> author <> " " <> when'
             ]
      -- git ends a non-empty message with a newline; an empty one stays empty.
      body = if BS.null message || "\n" `BS.isSuffixOf` message then message else message <> "\n"
  writeObject repo "commit" (BC.unlines headers <> "\n" <> body)

-- | The tree a commit points to, from its first line: "tree <hash>".
treeOf :: Repository -> String -> IO String
treeOf repo commitHash = do
  commit <- readObject repo commitHash
  if objectType commit /= "commit"
    then failWith (commitHash ++ " is a " ++ objectType commit ++ ", not a commit")
    else do
      let firstLine = BC.takeWhile (/= '\n') (objectContent commit)
      return (trim (BC.unpack (BS.drop 5 firstLine)))
  where
    trim = reverse . dropWhile isSpace . reverse . dropWhile isSpace

-- | Seconds since the epoch and the local UTC offset, like "1700000000 +0530".
timestamp :: IO BS.ByteString
timestamp = do
  now <- getPOSIXTime
  zone <- getCurrentTimeZone
  let seconds = floor now :: Integer
      offset = timeZoneMinutes zone
      sign = if offset < 0 then '-' else '+'
      (hours, minutes) = abs offset `divMod` 60
  return (BC.pack (printf "%d %c%02d%02d" seconds sign hours minutes))
