{-# LANGUAGE MultiWayIf #-}

module Main (main) where

import Control.Exception (IOException, try)
import Control.Monad (foldM, forM_, when)
import Data.IORef (IORef, newIORef, readIORef, writeIORef)
import Data.List (isPrefixOf, isSuffixOf, sort)
import GHC.IO.Encoding (setFileSystemEncoding, setForeignEncoding, setLocaleEncoding)
import Regex (Regex)
import Regex qualified
import System.Directory (doesDirectoryExist, doesFileExist, listDirectory)
import System.Environment (getArgs)
import System.Exit (ExitCode (..), exitWith)
import System.IO
import System.IO.Error (isDoesNotExistError)

data Options = Options
  { onlyMatching :: Bool
  , recursive :: Bool
  , colorWhen :: String
  , patternArg :: Maybe String
  , fileArgs :: [String]
  }

-- | Everything a search needs, plus whether anything matched or went wrong.
data Grep = Grep
  { grepRegex :: Regex
  , grepOptions :: Options
  , grepHighlight :: Bool
  , anyLineMatched :: IORef Bool
  , anyErrors :: IORef Bool
  }

usage :: String
usage = "Usage: ./your_program.sh [-E] [-o] [-r] [--color=WHEN] PATTERN [FILE...]"

main :: IO ()
main = do
  -- Read and write UTF-8 whatever the locale says. ROUNDTRIP carries bytes that
  -- aren't valid UTF-8 through unchanged rather than failing on them.
  encoding <- mkTextEncoding "UTF-8//ROUNDTRIP"
  setLocaleEncoding encoding
  setFileSystemEncoding encoding
  setForeignEncoding encoding
  mapM_ (`hSetEncoding` encoding) [stdin, stdout, stderr]
  hSetBuffering stdout (BlockBuffering Nothing)

  args <- getArgs
  options <- either failUsage pure (parseArgs args)
  source <- maybe (failUsage Nothing) pure (patternArg options)
  regex <- case Regex.compile source of
    Left err -> do
      hPutStrLn stderr ("grep: " ++ err)
      exitWith (ExitFailure 2)
    Right r -> pure r

  terminal <- hIsTerminalDevice stdout
  let color = colorWhen options
      highlight = color == "always" || (color == "auto" && terminal)
  matched <- newIORef False
  failed <- newIORef False
  code <- runGrep (Grep regex options highlight matched failed) (fileArgs options)
  hFlush stdout
  exitWith if code == 0 then ExitSuccess else ExitFailure code

failUsage :: Maybe String -> IO a
failUsage message = do
  forM_ message \m -> hPutStrLn stderr ("grep: " ++ m)
  hPutStrLn stderr usage
  exitWith (ExitFailure 2)

-- | Left carries the complaint, if there is one beyond the usage line.
parseArgs :: [String] -> Either (Maybe String) Options
parseArgs = go False (Options False False "never" Nothing [])
  where
    go _ options [] = Right options {fileArgs = reverse (fileArgs options)}
    go True options (arg : rest) = go True (positional options arg) rest
    go False options (arg : rest)
      | not ("-" `isPrefixOf` arg) || arg == "-" = go False (positional options arg) rest
      | arg == "--" = go True options rest
      | "--color" `isPrefixOf` arg =
          let value = if "--color=" `isPrefixOf` arg then drop (length "--color=") arg else "auto"
           in if value `elem` ["always", "never", "auto"]
                then go False options {colorWhen = value} rest
                else Left (Just ("invalid argument '" ++ value ++ "' for '--color'"))
      | arg == "-e", next : rest' <- rest = go False options {patternArg = Just next} rest'
      -- Short flags can be bunched together, as in -oE.
      | otherwise = foldM flag options (drop 1 arg) >>= \options' -> go False options' rest

    positional options arg = case patternArg options of
      Nothing -> options {patternArg = Just arg}
      Just _ -> options {fileArgs = arg : fileArgs options}

    flag options = \case
      'E' -> Right options -- extended syntax is the only kind we speak
      'o' -> Right options {onlyMatching = True}
      'r' -> Right options {recursive = True}
      c -> Left (Just ("invalid option -- '" ++ [c] ++ "'"))

-- | Returns grep's exit code: 0 if something matched, 1 if nothing did, 2 if something went wrong.
runGrep :: Grep -> [FilePath] -> IO Int
runGrep grep files = do
  let options = grepOptions grep
  case files of
    []
      | recursive options -> searchTree grep "." True
      | otherwise -> getContents' >>= search grep Nothing
    _ -> forM_ files \file -> do
      isDirectory <- doesDirectoryExist file
      if isDirectory
        then
          if recursive options
            then searchTree grep file False
            else reportError grep (file ++ ": Is a directory")
        else searchFile grep file file (length files > 1)
  failed <- readIORef (anyErrors grep)
  matched <- readIORef (anyLineMatched grep)
  pure if failed then 2 else if matched then 0 else 1

-- | With -r, every match gets its file's path in front, even if only one file turns up.
searchTree :: Grep -> FilePath -> Bool -> IO ()
searchTree grep root fromCurrentDirectory =
  -- Searching "." shows paths like grep does: fruits.txt, not ./fruits.txt.
  -- A trailing slash on the directory is dropped, so dir/ gives dir/fruits.txt.
  walk grep root (if fromCurrentDirectory then "" else trimSlashes root ++ "/")
  where
    trimSlashes name
      | length name > 1 && "/" `isSuffixOf` name = trimSlashes (init name)
      | otherwise = name

-- | Depth first, in name order.
walk :: Grep -> FilePath -> String -> IO ()
walk grep directory prefix = do
  listing <- try (listDirectory directory) :: IO (Either IOException [FilePath])
  case listing of
    Left err -> reportError grep (prefix ++ ": " ++ show err)
    Right entries -> forM_ (sort entries) \entry -> do
      let path = directory ++ "/" ++ entry
          name = prefix ++ entry
      isDirectory <- doesDirectoryExist path
      if isDirectory
        then walk grep path (name ++ "/")
        else do
          isFile <- doesFileExist path
          when isFile (searchFile grep path name True)

searchFile :: Grep -> FilePath -> String -> Bool -> IO ()
searchFile grep path name showName = do
  result <- try (readFile' path) :: IO (Either IOException String)
  case result of
    Left err
      | isDoesNotExistError err -> reportError grep (name ++ ": No such file or directory")
      | otherwise -> reportError grep (name ++ ": " ++ show err)
    Right content -> search grep (if showName then Just name else Nothing) content

search :: Grep -> Maybe String -> String -> IO ()
search grep fileName content = forM_ (splitLines content) \line ->
  case Regex.find regex line 0 of
    Nothing -> pure ()
    Just _ -> do
      writeIORef (anyLineMatched grep) True
      if
        | onlyMatching (grepOptions grep) ->
            forM_ (matchesIn regex line) \(from, to) -> putLine (paint (slice from to line))
        | grepHighlight grep -> putLine (highlightMatches line)
        | otherwise -> putLine line
  where
    regex = grepRegex grep
    prefix = maybe "" (++ ":") fileName
    -- grep ends lines with \n everywhere.
    putLine text = hPutStr stdout (prefix ++ text ++ "\n")
    paint text
      | grepHighlight grep = "\ESC[01;31m" ++ text ++ "\ESC[m"
      | otherwise = text
    highlightMatches line = go 0 (matchesIn regex line)
      where
        go written [] = drop written line
        go written ((from, to) : rest) = slice written from line ++ paint (slice from to line) ++ go to rest

-- | Every non-overlapping match in the line, left to right. Empty matches are
-- skipped over, since there's nothing in them to print or colour.
matchesIn :: Regex -> String -> [(Int, Int)]
matchesIn regex line = go 0
  where
    size = length line
    go from
      | from > size = []
      | otherwise = case Regex.find regex line from of
          Nothing -> []
          Just (start, end)
            | start == end -> go (start + 1)
            | otherwise -> (start, end) : go end

slice :: Int -> Int -> String -> String
slice from to = take (to - from) . drop from

-- | Lines split on \n. A newline at the very end finishes the last line rather
-- than starting a new one. Completely empty input still counts as one empty
-- line, so a pattern like \d? can match it.
splitLines :: String -> [String]
splitLines "" = [""]
splitLines text = go text
  where
    go str = case break (== '\n') str of
      (line, []) -> [line]
      (line, _ : more)
        | null more -> [line]
        | otherwise -> line : go more

reportError :: Grep -> String -> IO ()
reportError grep message = do
  hFlush stdout
  hPutStrLn stderr ("grep: " ++ message)
  writeIORef (anyErrors grep) True
