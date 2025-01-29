module Main (main) where

import Control.Exception (IOException, catch, throwIO)
import Data.ByteString.Builder (Builder, hPutBuilder, intDec, stringUtf8)
import Data.Char (isSpace)
import Data.List (dropWhileEnd, intercalate, isPrefixOf, sort)
import Database
import Query (QueryError (..), run)
import Schema
import Sql (parseSelect)
import System.Environment (getArgs)
import System.Exit (exitFailure)
import System.IO (hFlush, hPutStrLn, hSetBinaryMode, hSetEncoding, stderr, stdout, utf8)
import System.IO.Error (ioeGetErrorString, isUserError)

-- | ./your_program.sh <database path> <command>
main :: IO ()
main = do
  args <- getArgs
  -- Lines end in "\n" even on Windows, the way the sqlite3 shell prints them.
  hSetBinaryMode stdout True
  hSetEncoding stderr utf8
  case args of
    path : command : _ -> (withDatabase path (execute (strip command)) >>= hPutBuilder stdout) `catch` queryFailed `catch` ioFailed
    _ -> hPutStrLn stderr "usage: ./your_program.sh <database path> <command>" >> exitFailure
  where
    strip = dropWhileEnd isSpace . dropWhile isSpace

    queryFailed (QueryError message) = failWith message

    ioFailed :: IOException -> IO ()
    ioFailed err = failWith (if isUserError err then ioeGetErrorString err else show err)

    failWith message = hFlush stdout >> hPutStrLn stderr ("Error: " ++ message) >> exitFailure

execute :: String -> Database -> IO Builder
execute command database = case command of
  ".dbinfo" -> dbinfo database
  ".tables" -> tables database
  _
    | "." `isPrefixOf` command -> throwIO (QueryError ("unknown command: " ++ command))
    | otherwise -> either (throwIO . QueryError) (run database) (parseSelect command)

dbinfo :: Database -> IO Builder
dbinfo database = do
  entries <- schema database
  let count = length (filter ((== "table") . entryType) entries)
  pure $
    stringUtf8 "database page size: " <> intDec (pageSize database) <> stringUtf8 "\n"
      <> stringUtf8 "number of tables: " <> intDec count <> stringUtf8 "\n"

-- | Like the sqlite3 shell: sorted, and without SQLite's own sqlite_ tables.
tables :: Database -> IO Builder
tables database = do
  entries <- schema database
  let names = sort [entryName entry | entry <- entries, entryType entry == "table", not ("sqlite_" `isPrefixOf` entryName entry)]
  pure (stringUtf8 (intercalate " " names ++ "\n"))
