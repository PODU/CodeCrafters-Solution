{-# LANGUAGE OverloadedStrings #-}

module Main (main) where

import Clone (cloneInto)
import Commits (commitTree)
import Control.Exception (SomeException, catch, displayException, fromException, throwIO)
import qualified Data.ByteString as BS
import qualified Data.ByteString.Char8 as BC
import Data.List (dropWhileEnd, intercalate, isSuffixOf)
import Repository
import System.Directory (createDirectoryIfMissing, getCurrentDirectory, makeAbsolute)
import System.Environment (getArgs)
import System.Exit (ExitCode (..), exitWith)
import System.IO (hPutStrLn, hSetBinaryMode, stderr, stdout)
import System.IO.Error (ioeGetErrorString, isUserError)
import Trees (Entry (..), isTree, parseTree, writeTree)

main :: IO ()
main = do
  -- Blob contents must come out exactly as stored, with no newline translation.
  hSetBinaryMode stdout True
  args <- getArgs
  case args of
    [] -> do
      hPutStrLn stderr "usage: ./your_program.sh <command> [<args>]"
      exitWith (ExitFailure 1)
    command : rest -> do
      repo <- openRepository <$> getCurrentDirectory
      run repo command rest `catch` fatal

-- | Like git, errors print "fatal: ..." and exit with 128.
fatal :: SomeException -> IO ()
fatal e = case fromException e of
  Just code -> throwIO (code :: ExitCode)
  Nothing -> do
    hPutStrLn stderr ("fatal: " ++ describe)
    exitWith (ExitFailure 128)
  where
    describe = case fromException e of
      Just ioe | isUserError ioe -> ioeGetErrorString ioe
      _ -> displayException e

run :: Repository -> String -> [String] -> IO ()
run repo command args = case (command, args) of
  ("init", _) -> do
    initRepository repo "main"
    putStrLn "Initialized git directory"
  ("cat-file", [flag, hash]) -> catFile repo flag hash
  ("hash-object", flag : _) -> do
    let write = flag == "-w"
    content <- BS.readFile (last args)
    hash <- if write then writeObject repo "blob" content else return (hashObject "blob" content)
    putStrLn hash
  ("ls-tree", flag : _) -> do
    tree <- readObject repo (last args)
    if objectType tree /= "tree"
      then failWith "not a tree object"
      else printTree (flag == "--name-only") (objectContent tree)
  ("write-tree", _) -> do
    hash <- writeTree repo (workTree repo)
    -- An empty work tree still has a tree: the empty one.
    maybe (writeObject repo "tree" BS.empty) return hash >>= putStrLn
  ("commit-tree", tree : rest) -> do
    let (parents, messages) = commitArguments rest
    message <- fsBytes (intercalate "\n\n" messages)
    commitTree repo tree parents message >>= putStrLn
  ("clone", url : rest) -> do
    let directory = case rest of
          given : _ -> given
          [] -> defaultDirectoryFor url
    target <- makeAbsolute directory
    createDirectoryIfMissing True target
    cloneInto url target
  _
    | command `elem` ["cat-file", "hash-object", "ls-tree", "commit-tree", "clone"] ->
        failWith ("missing arguments for " ++ command)
    | otherwise -> do
        hPutStrLn stderr ("Unknown command: " ++ command)
        exitWith (ExitFailure 1)

catFile :: Repository -> String -> String -> IO ()
catFile repo flag hash = do
  object <- readObject repo hash
  case flag of
    "-t" -> putStrLn (objectType object)
    "-s" -> print (BS.length (objectContent object))
    "-p"
      | objectType object == "tree" -> printTree False (objectContent object)
      -- No newline of our own: blob contents come out exactly as stored.
      | otherwise -> BS.putStr (objectContent object)
    _ -> failWith ("unknown cat-file option " ++ flag)

printTree :: Bool -> BS.ByteString -> IO ()
printTree namesOnly content = mapM_ printEntry (parseTree content)
  where
    printEntry entry
      | namesOnly = BS.putStr (entryName entry <> "\n")
      | otherwise =
          -- The stored mode for a directory is 40000, but ls-tree pads it to six digits.
          let mode = entryMode entry
              padded = BC.replicate (6 - BS.length mode) '0' <> mode
              kind
                | isTree entry = "tree"
                | mode == "160000" = "commit"
                | otherwise = "blob"
           in BS.putStr (BS.concat [padded, " ", kind, " ", BC.pack (entryHash entry), "\t", entryName entry, "\n"])

-- | commit-tree <tree> [-p <parent>]... -m <message>. Several -m flags become
-- separate paragraphs, the way git does it.
commitArguments :: [String] -> ([String], [String])
commitArguments = go [] []
  where
    go parents messages ("-p" : parent : rest) = go (parents ++ [parent]) messages rest
    go parents messages ("-m" : message : rest) = go parents (messages ++ [message]) rest
    go parents messages (_ : rest) = go parents messages rest
    go parents messages [] = (parents, messages)

-- | Like git: https://github.com/user/project.git clones into "project".
defaultDirectoryFor :: String -> String
defaultDirectoryFor url =
  let name = reverse (takeWhile (/= '/') (reverse (dropWhileEnd (== '/') url)))
   in if ".git" `isSuffixOf` name then take (length name - 4) name else name
