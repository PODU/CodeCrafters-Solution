{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE ScopedTypeVariables #-}

-- | A POSIX-ish shell: builtins, quoting, redirection, pipelines, background jobs,
-- history, TAB completion and $VAR expansion.
module Main (main) where

import Control.Concurrent (forkIO, threadDelay)
import Control.Concurrent.MVar
import Control.Exception
import Control.Monad
import Data.Bits ((.&.), shiftL, (.|.))
import Data.Char (chr, isAlpha, isAlphaNum, isDigit, isSpace, ord)
import Data.IORef
import Data.Function (on)
import Data.List (groupBy, isPrefixOf, nub, sort, sortOn)
import Data.Maybe (fromMaybe, isJust, isNothing)
import Foreign.Marshal.Alloc (allocaBytes)
import System.Directory
import System.Environment (getEnvironment, lookupEnv)
import System.Exit
import System.FilePath (splitSearchPath, (</>))
import System.IO
import System.IO.Error (isDoesNotExistError, isEOFError)
import System.Process
import Text.Printf (printf)

data Redirection = Redirection {rFd :: Int, rTarget :: String, rAppend :: Bool}

data Command = Command {cArgv :: [String], cRedirections :: [Redirection]}

-- | A whole input line: one command, or several joined by pipes, maybe ending in &.
data ParsedLine = ParsedLine {pCommands :: [Command], pBackground :: Bool}

isNameChar :: Char -> Bool
isNameChar c = c == '_' || (c < '\x80' && isAlphaNum c)

isValidName :: String -> Bool
isValidName (c : rest) = (c == '_' || (c < '\x80' && isAlpha c)) && all isNameChar rest
isValidName [] = False

data ParserState = ParserState
  { psWord :: String -- reversed
  , psInWord :: Bool
  , psPlain :: Bool -- the current word has no quotes, escapes or expansions
  , psArgv :: [String] -- reversed
  , psRedirections :: [Redirection] -- reversed
  , psCommands :: [Command] -- reversed
  , psHasContent :: Bool
  , psTarget :: Maybe (Int, Bool) -- waiting for the file name after > or >>
  , psBackground :: Bool
  }

-- | Turns a line into commands: quotes, escapes, $VAR expansion and the |, & and >
-- operators, in one pass. Expansion happens here because word splitting depends on
-- the quotes around a value. Left is the token of a syntax error.
parseLine :: (String -> Maybe String) -> String -> Either String ParsedLine
parseLine lookupVar = go initial
  where
    initial = ParserState "" False True [] [] [] False Nothing False

    startWord s = s {psInWord = True, psPlain = if psInWord s then psPlain s else True, psHasContent = True}
    startQuoted s = (startWord s) {psPlain = False}
    addChar c s = s {psWord = c : psWord s}
    addText t s = s {psWord = reverse t ++ psWord s}

    endWord s
      | not (psInWord s) = s
      | otherwise =
          let word = reverse (psWord s)
              cleared = s {psWord = "", psInWord = False}
           in case psTarget s of
                Just (fd, app) -> cleared {psRedirections = Redirection fd word app : psRedirections s, psTarget = Nothing}
                Nothing -> cleared {psArgv = word : psArgv s}

    endCommand s =
      s
        { psCommands = Command (reverse (psArgv s)) (reverse (psRedirections s)) : psCommands s
        , psArgv = []
        , psRedirections = []
        , psHasContent = False
        }

    finish s0 =
      let s = endWord s0
       in if isJust (psTarget s)
            then Left "newline"
            else
              if psHasContent s
                then Right (ParsedLine (reverse (psCommands (endCommand s))) (psBackground s))
                else
                  if null (psCommands s)
                    then Right (ParsedLine [] (psBackground s))
                    else Left "newline" -- the line ended right after a |
    go s [] = finish s
    go s ('\'' : rest) =
      let (quoted, after) = break (== '\'') rest
       in go (addText quoted (startQuoted s)) (drop 1 after)
    go s ('"' : rest) = doubleQuoted (startQuoted s) rest
    go s ('\\' : c : rest) = go (addChar c (startQuoted s)) rest
    go s ['\\'] = go (startQuoted s) []
    go s ('$' : rest) = expand False s rest go
    go s ('|' : rest) =
      let s' = endWord s
       in if isJust (psTarget s') || not (psHasContent s') then Left "|" else go (endCommand s') rest
    go s ('&' : rest) =
      let s' = endWord s
       in -- There's no && or mid-line &, so the only legal place is the very end.
          if isJust (psTarget s') || not (psHasContent s') || not (all isSpace rest)
            then Left "&"
            else go s' {psBackground = True} []
    go s ('>' : rest) =
      -- The 2 in `cmd 2> file` arrives as an ordinary word, so claim it here.
      -- `cmd "2"> file` and `cmd a2> file` stay as normal arguments.
      let (fd, s1) =
            if psInWord s && psPlain s && psWord s `elem` ["1", "2"]
              then (read (psWord s), s {psWord = "", psInWord = False})
              else (1, s)
          s2 = endWord s1
          (app, rest') = case rest of
            '>' : more -> (True, more)
            _ -> (False, rest)
       in if isJust (psTarget s2)
            then Left ">"
            else go s2 {psTarget = Just (fd, app), psHasContent = True} rest'
    go s ('~' : rest)
      | not (psInWord s)
      , standsAlone rest
      , Just home <- lookupVar "HOME" =
          go (addText home (startQuoted s)) rest
      | otherwise = go (addChar '~' (startWord s)) rest
    go s (c : rest)
      | isSpace c = go (endWord s) rest
      | otherwise = go (addChar c (startWord s)) rest

    standsAlone [] = True
    standsAlone (c : _) = c == '/' || isSpace c

    doubleQuoted s [] = go s []
    doubleQuoted s ('"' : rest) = go s rest
    doubleQuoted s ('\\' : c : rest)
      | c `elem` "\"\\$`\n" = doubleQuoted (addChar c s) rest
    doubleQuoted s ('$' : rest) = expand True s rest doubleQuoted
    doubleQuoted s (c : rest) = doubleQuoted (addChar c s) rest

    -- \$NAME and \${NAME}. Anything else starting with $ is just a dollar sign.
    expand quoted s rest continue =
      let literal = continue (addChar '$' (if quoted then s else startWord s)) rest
       in case rest of
            '{' : more -> case break (== '}') more of
              (name, '}' : after) | isValidName name -> substitute name after
              _ -> literal
            _ ->
              let (name, after) = span isNameChar rest
               in if isValidName name then substitute name after else literal
      where
        substitute name after =
          let s' = s {psPlain = False, psHasContent = True}
           in case lookupVar name of
                Nothing -> continue s' after -- an unset name adds nothing, not even a word
                Just value
                  | quoted -> continue (addText value s') after
                  | otherwise -> continue ((splitInto s' value) {psPlain = False}) after
        -- Unquoted values are split on whitespace into separate words.
        splitInto st [] = st
        splitInto st (c : cs)
          | isSpace c = splitInto (endWord st) cs
          | otherwise = splitInto (addChar c (startWord st)) cs

data Pipeline = Pipeline
  { plProcesses :: [ProcessHandle]
  , plLast :: IO Bool -- has the last command finished?
  , plWaitLast :: IO ()
  , plRelease :: IO () -- lets a background job's output through, once "[n] pid" is out
  }

data Job = Job {jNumber :: Int, jPipeline :: Pipeline, jCommand :: String}

data Shell = Shell
  { shCwd :: FilePath -- logical: the path the user went through, symlinks untouched
  , shVariables :: [(String, Maybe String)] -- Nothing: declared without a value
  , shScripts :: [(String, String)]
  , shHistory :: [String] -- oldest first
  , shSaved :: Int -- entries before this index are already on disk, so -a skips them
  , shJobs :: [Job]
  , shExit :: Maybe Int
  }

type ShellRef = IORef Shell

builtinNames :: [String]
builtinNames = ["cd", "complete", "declare", "echo", "exit", "history", "jobs", "pwd", "type"]

isBuiltin :: String -> Bool
isBuiltin = (`elem` builtinNames)

-- | Shell variables win, then the environment.
variable :: Shell -> [(String, String)] -> String -> Maybe String
variable sh env name = case lookup name (shVariables sh) of
  Just (Just value) -> Just value
  _ -> lookup name env

-- | An absolute, lexically normalised path. Symlinks are left alone, so pwd shows the
-- path the user went through.
resolvePath :: Shell -> FilePath -> FilePath
resolvePath sh path =
  let joined = if "/" `isPrefixOf` path then path else shCwd sh ++ "/" ++ path
      parts = foldl step [] (splitOn '/' joined)
      step acc part
        | part == "" || part == "." = acc
        | part == ".." = if null acc then acc else init acc
        | otherwise = acc ++ [part]
   in '/' : joinWith "/" parts

splitOn :: Char -> String -> [String]
splitOn sep text = case break (== sep) text of
  (chunk, []) -> [chunk]
  (chunk, _ : rest) -> chunk : splitOn sep rest

joinWith :: String -> [String] -> String
joinWith _ [] = ""
joinWith sep (x : xs) = x ++ concatMap (sep ++) xs

isExecutableFile :: FilePath -> IO Bool
isExecutableFile path = do
  isFile <- doesFileExist path
  if not isFile then return False else (executable <$> getPermissions path) `catch` \(_ :: IOException) -> return False

pathDirectories :: IO [FilePath]
pathDirectories = maybe [] (filter (not . null) . splitSearchPath) <$> lookupEnv "PATH"

-- | Where running a name would land: a PATH search, unless it contains a slash.
locate :: Shell -> String -> IO (Maybe FilePath)
locate sh name
  | '/' `elem` name = do
      let path = resolvePath sh name
      ok <- isExecutableFile path
      return (if ok then Just path else Nothing)
  | otherwise = firstJustM =<< map candidate <$> pathDirectories
  where
    candidate dir = do
      let path = dir </> name
      ok <- isExecutableFile path
      return (if ok then Just path else Nothing)
    firstJustM [] = return Nothing
    firstJustM (m : ms) = m >>= maybe (firstJustM ms) (return . Just)

-- | Writes text and flushes, ignoring a reader that has gone away.
say :: Handle -> String -> IO ()
say h text = (hPutStr h text >> hFlush h) `catch` \(_ :: IOException) -> return ()

formatHistory :: [String] -> Int -> String
formatHistory entries limit =
  let start = max 0 (length entries - limit)
   in concat [printf "%5d  %s\n" n e | (n, e) <- drop start (zip [1 :: Int ..] entries)]

runBuiltin :: ShellRef -> [String] -> Handle -> Handle -> IO ()
runBuiltin ref argv out err = do
  sh <- readIORef ref
  env <- getEnvironment
  case argv of
    ("echo" : args) -> say out (unwords args ++ "\n")
    ("exit" : args) -> modifyIORef ref (\s -> s {shExit = Just (exitStatus args)})
    ("pwd" : _) -> say out (shCwd sh ++ "\n")
    ("cd" : args) -> cd sh (case args of (t : _) -> Just t; [] -> variable sh env "HOME")
    ("type" : names) -> forM_ names $ \name ->
      if isBuiltin name
        then say out (name ++ " is a shell builtin\n")
        else locate sh name >>= \case
          Just location -> say out (name ++ " is " ++ location ++ "\n")
          Nothing -> say err (name ++ ": not found\n")
    ("history" : args) -> history sh args
    ("jobs" : _) -> reportJobs ref out True
    ("complete" : args) -> complete sh args
    ("declare" : args) -> declare sh env args
    _ -> return ()
  where
    exitStatus [] = 0
    exitStatus (arg : _) = case reads arg of
      [(n, "")] -> n
      _ -> 2

    cd _ Nothing = say err "cd: HOME not set\n"
    cd sh (Just target) = do
      let directory = resolvePath sh target
      isDir <- doesDirectoryExist directory
      exists <- doesPathExist directory
      if isDir
        then do
          setCurrentDirectory directory
          modifyIORef ref (\s -> s {shCwd = directory})
        else
          say err $
            "cd: " ++ target ++ (if exists then ": Not a directory\n" else ": No such file or directory\n")

    history sh [] = say out (formatHistory (shHistory sh) maxBound)
    history sh (option : rest)
      | option `elem` ["-r", "-w", "-a"] = do
          histfile <- lookupEnv "HISTFILE"
          case listToMaybe' rest `orElse` histfile of
            Nothing -> say err ("history: " ++ option ++ ": needs a file name\n")
            Just file -> do
              let path = resolvePath sh file
              result <- try $ case option of
                "-r" -> do
                  text <- readFile' path
                  modifyIORef ref (\s -> s {shHistory = shHistory s ++ filter (not . all isSpace) (lines text)})
                "-w" -> do
                  writeFile path (concatMap (++ "\n") (shHistory sh))
                  modifyIORef ref (\s -> s {shSaved = length (shHistory s)})
                _ -> appendUnsaved ref path
              case result of
                Left (e :: IOException)
                  | isDoesNotExistError e -> say err ("history: " ++ file ++ ": No such file or directory\n")
                  | otherwise -> say err ("history: " ++ file ++ ": " ++ show e ++ "\n")
                Right () -> return ()
      | option == "-c" = modifyIORef ref (\s -> s {shHistory = [], shSaved = 0})
      | not (null option) && all isDigit option = say out (formatHistory (shHistory sh) (read option))
      | otherwise = say err ("history: " ++ option ++ ": numeric argument required\n")

    complete sh args =
      let scripts = shScripts sh
          (option, names) = case args of
            [] -> ("-p", [])
            (o : ns) -> (o, ns)
       in case option of
            "-C" -> case names of
              (script : commands@(_ : _)) ->
                modifyIORef ref (\s -> s {shScripts = [(c, script) | c <- commands] ++ filter ((`notElem` commands) . fst) (shScripts s)})
              _ -> say err "complete: usage: complete -C script name [name ...]\n"
            "-r"
              | null names -> modifyIORef ref (\s -> s {shScripts = []})
              | otherwise -> modifyIORef ref (\s -> s {shScripts = filter ((`notElem` names) . fst) (shScripts s)})
            "-p" -> forM_ (if null names then sort (map fst scripts) else names) $ \name ->
              case lookup name scripts of
                Just script -> say out ("complete -C '" ++ script ++ "' " ++ name ++ "\n")
                Nothing -> say err ("complete: " ++ name ++ ": no completion specification\n")
            _ -> say err ("complete: " ++ option ++ ": invalid option\n")

    declare sh env args
      | null args || args == ["-p"] = mapM_ (describe sh env) (sort (map fst (shVariables sh)))
      | head args == "-p" = mapM_ (describe sh env) (tail args)
      | otherwise = forM_ args $ \assignment -> do
          let (name, rest) = break (== '=') assignment
          if not (isValidName name)
            then say err ("declare: `" ++ assignment ++ "': not a valid identifier\n")
            else case rest of
              '=' : value -> modifyIORef ref (\s -> s {shVariables = (name, Just value) : filter ((/= name) . fst) (shVariables s)})
              _ -> modifyIORef ref $ \s ->
                -- declared, but with no value yet (an existing value is kept)
                if isJust (lookup name (shVariables s)) then s else s {shVariables = (name, Nothing) : shVariables s}

    describe sh env name = case lookup name (shVariables sh) of
      Just Nothing -> say out ("declare -- " ++ name ++ "\n")
      Just (Just value) -> say out ("declare -- " ++ name ++ "=\"" ++ escape value ++ "\"\n")
      Nothing -> case lookup name env of
        Just value -> say out ("declare -x " ++ name ++ "=\"" ++ escape value ++ "\"\n")
        Nothing -> say err ("declare: " ++ name ++ ": not found\n")

    escape = concatMap (\c -> if c `elem` "\\\"$`" then ['\\', c] else [c])
    listToMaybe' (x : _) = Just x
    listToMaybe' [] = Nothing
    orElse (Just x) _ = Just x
    orElse Nothing y = y

appendUnsaved :: ShellRef -> FilePath -> IO ()
appendUnsaved ref path = do
  sh <- readIORef ref
  appendFile path (concatMap (++ "\n") (drop (shSaved sh) (shHistory sh)))
  modifyIORef ref (\s -> s {shSaved = length (shHistory s)})

-- | How long the rest of a pipeline gets once its last command is done.
stragglerGraceMicros :: Int
stragglerGraceMicros = 200000

finished :: ProcessHandle -> IO Bool
finished ph = isJust <$> getProcessExitCode ph

-- | Waits, carrying on if Ctrl-C arrives meanwhile (that's for the child, not us).
waitQuietly :: ProcessHandle -> IO ()
waitQuietly ph = void (waitForProcess ph) `catch` \case
  UserInterrupt -> waitQuietly ph
  e -> throwIO e

waitPipeline :: Pipeline -> IO ()
waitPipeline pl = do
  plWaitLast pl
  -- `tail -f f | head -n 5` would hang if we waited for tail, which only notices that
  -- head is gone on its next write. So the rest get a moment, then they're stopped.
  let poll remaining = do
        done <- and <$> mapM finished (plProcesses pl)
        unless (done || remaining <= 0) $ threadDelay 2000 >> poll (remaining - 2000)
  poll stragglerGraceMicros
  stopStragglers pl

stopStragglers :: Pipeline -> IO ()
stopStragglers pl = forM_ (plProcesses pl) $ \ph -> do
  done <- finished ph
  unless done $ terminateProcess ph >> waitQuietly ph

-- | Prints finished jobs, and running ones too for the jobs builtin, then forgets the finished.
reportJobs :: ShellRef -> Handle -> Bool -> IO ()
reportJobs ref out includeRunning = do
  jobs <- shJobs <$> readIORef ref
  let total = length jobs
  kept <- fmap concat . forM (zip [0 ..] jobs) $ \(i, job) -> do
    let marker = case total - 1 - i of
          0 -> '+'
          1 -> '-'
          _ -> ' '
    done <- plLast (jPipeline job)
    if done
      then do
        say out (printf "[%d]%c  %-24s%s\n" (jNumber job) marker "Done" (jCommand job))
        stopStragglers (jPipeline job)
        return []
      else do
        when includeRunning $
          say out (printf "[%d]%c  %-24s%s &\n" (jNumber job) marker "Running" (jCommand job))
        return [job]
  modifyIORef ref (\s -> s {shJobs = kept})

-- | Where a command's output goes. Nothing means "wherever the pipeline sends it".
data Targets = Targets {tStdout :: Maybe FilePath, tStderr :: Maybe FilePath}

-- | Creates or truncates every target up front, like a shell does before running
-- anything. After that every writer appends, so `cmd > f 2> f` doesn't overwrite itself.
-- Nothing, after complaining, if a target can't be opened.
openRedirections :: Shell -> Command -> IO (Maybe Targets)
openRedirections sh command = go (Targets Nothing Nothing) (cRedirections command)
  where
    go targets [] = return (Just targets)
    go targets (r : rs) = do
      let path = resolvePath sh (rTarget r)
      isDir <- doesDirectoryExist path
      result <- if isDir then return (Left ()) else either (\(_ :: IOException) -> Left ()) Right <$> try (withFile path (if rAppend r then AppendMode else WriteMode) (const (return ())))
      case result of
        Left () -> do
          parentOk <- doesDirectoryExist (resolvePath sh (rTarget r ++ "/.."))
          let reason
                | isDir = "Is a directory"
                | parentOk = "Permission denied"
                | otherwise = "No such file or directory"
          say stderr (rTarget r ++ ": " ++ reason ++ "\n")
          return Nothing
        Right () -> go (if rFd r == 2 then targets {tStderr = Just path} else targets {tStdout = Just path}) rs

appendHandle :: FilePath -> IO Handle
appendHandle path = do
  h <- openFile path AppendMode
  hSetEncoding h utf8
  return h

-- | Runs a builtin, or reports an unknown command, which obeys 2> just the same.
runInternally :: ShellRef -> Command -> Targets -> Maybe Handle -> Bool -> IO ()
runInternally ref command targets sink inSubshell = case cArgv command of
  [] -> return ()
  argv@(name : _) -> do
    out <- maybe (return (fromMaybe stdout sink)) appendHandle (tStdout targets)
    err <- maybe (return stderr) appendHandle (tStderr targets)
    let run
          | not (isBuiltin name) = say err (name ++ ": command not found\n")
          -- In a pipeline each part is really a subshell, so cd and exit can't affect us.
          | inSubshell && name `elem` ["cd", "exit"] = return ()
          | otherwise = runBuiltin ref argv out err
    run `finally` do
      when (isJust (tStdout targets)) (hClose out)
      when (isJust (tStderr targets)) (hClose err)

startPipeline :: ShellRef -> [Command] -> Bool -> IO Pipeline
startPipeline ref commands background = do
  sh <- readIORef ref
  targets <- mapM (openRedirections sh) commands
  let count = length commands
      inline = count == 1 && not background
  programs <- forM (zip commands targets) $ \(command, target) -> case (cArgv command, target) of
    (name : _, Just _) | not (isBuiltin name) -> locate sh name
    _ -> return Nothing

  if inline && isNothing (head programs)
    then do
      -- A lone foreground builtin runs right here, so cd and exit work.
      forM_ (head targets) $ \t -> runInternally ref (head commands) t Nothing False
      return (Pipeline [] (return True) (return ()) (return ()))
    else do
      -- pipes!!i connects command i to command i+1
      pipes <- replicateM (count - 1) createPipe
      release <- newIORef (return ())
      results <- forM (zip3 [0 ..] commands (zip targets programs)) $ \(i, command, (target, program)) -> do
        let input = if i > 0 then Just (fst (pipes !! (i - 1))) else Nothing
            output = if i < count - 1 then Just (snd (pipes !! i)) else Nothing
        case (target, program) of
          (Just t, Just _) -> do
            stdinStream <- case input of
              Just h -> return (UseHandle h)
              Nothing | background -> UseHandle <$> openFile "/dev/null" ReadMode
              Nothing -> return Inherit
            stdoutStream <- case tStdout t of
              Just path -> do
                mapM_ hClose output
                UseHandle <$> appendHandle path
              -- A background job's output goes through us, so it can't beat its
              -- "[n] pid" line: the program may well be running before we know its pid.
              Nothing | background && i == count - 1 -> do
                (from, to) <- createPipe
                writeIORef release (void (forkIO (forwardOutput from)))
                return (UseHandle to)
              Nothing -> return (maybe Inherit UseHandle output)
            stderrStream <- maybe (return Inherit) (fmap UseHandle . appendHandle) (tStderr t)
            -- argv[0] stays as typed: the program is found through PATH (or relative
            -- to the cwd) and sees its own short name.
            let spec = (proc (head (cArgv command)) (tail (cArgv command)))
                  { cwd = Just (shCwd sh), std_in = stdinStream, std_out = stdoutStream, std_err = stderrStream, close_fds = True }
            started <- try (createProcess spec)
            case started of
              Right (_, _, _, ph) -> return (Left ph)
              Left (e :: IOException) -> do
                say stderr (head (cArgv command) ++ ": " ++ show e ++ "\n")
                return (Right (return ()))
          _ -> do
            -- Builtins never read stdin. Closing the pipe makes the writer get SIGPIPE,
            -- which is how `ls | type exit` stays quiet.
            mapM_ hClose input
            done <- newEmptyMVar
            _ <- forkIO $ do
              forM_ output (`hSetEncoding` utf8)
              (forM_ target $ \t -> runInternally ref command t output True)
                `finally` (mapM_ (\h -> hClose h `catch` \(_ :: IOException) -> return ()) output >> putMVar done ())
            return (Right (readMVar done))
      let processes = [ph | Left ph <- results]
      releaseOutput <- readIORef release
      return $ case last results of
        Left ph -> Pipeline processes (finished ph) (waitQuietly ph) releaseOutput
        Right waitBuiltin -> Pipeline processes (return True) waitBuiltin releaseOutput

-- | Copies a background job's output to ours, bytes as they are.
forwardOutput :: Handle -> IO ()
forwardOutput from = (allocaBytes size loop `catch` \(_ :: IOException) -> return ()) `finally` hClose from
  where
    size = 8192
    loop buffer = do
      n <- hGetBufSome from buffer size
      when (n > 0) $ hPutBuf stdout buffer n >> hFlush stdout >> loop buffer

-- | What TAB should do: Left is the new text for line[wordStart, cursor); Right lists what
-- the user could pick from (empty when nothing matched).
data Completion = Completion {cpStart :: Int, cpResult :: Either String [String]}

data WordUnderCursor = WordUnderCursor {wEarlier :: [String], wText :: String, wStart :: Int, wAfterRedirection :: Bool}

scanWord :: String -> WordUnderCursor
scanWord = go (WordUnderCursor [] "" 0 False) Nothing 0
  where
    done w = w {wText = reverse (wText w), wEarlier = reverse (wEarlier w)}
    push c w = w {wText = c : wText w}
    finishWord next w
      | null (wText w) = w {wStart = next}
      | otherwise =
          w
            { wEarlier = if wAfterRedirection w then wEarlier w else reverse (wText w) : wEarlier w
            , wText = ""
            , wAfterRedirection = False
            , wStart = next
            }
    go w _ _ [] = done w
    go w (Just '\'') i (c : cs)
      | c == '\'' = go w Nothing (i + 1) cs
      | otherwise = go (push c w) (Just '\'') (i + 1) cs
    go w (Just q) i (c : cs)
      | c == '"' = go w Nothing (i + 1) cs
      | c == '\\', (n : rest) <- cs, n `elem` "\"\\$`" = go (push n w) (Just q) (i + 2) rest
      | otherwise = go (push c w) (Just q) (i + 1) cs
    go w Nothing i (c : cs)
      | c == '\'' || c == '"' = go w (Just c) (i + 1) cs
      | c == '\\', (n : rest) <- cs = go (push n w) Nothing (i + 2) rest
      | isSpace c = go (finishWord (i + 1) w) Nothing (i + 1) cs
      | c == '|' || c == '&' = go ((finishWord (i + 1) w) {wEarlier = [], wAfterRedirection = False}) Nothing (i + 1) cs
      | c == '>' = go ((finishWord (i + 1) w) {wAfterRedirection = True}) Nothing (i + 1) cs
      | otherwise = go (push c w) Nothing (i + 1) cs

charsToEscape :: String
charsToEscape = " \t'\"\\$&|<>;()*?#`!"

-- | One match is completed in full, several are completed as far as they agree, and
-- otherwise the user has a choice to make. Candidates are (name, is a directory).
choose :: WordUnderCursor -> String -> [(String, Bool)] -> Bool -> Completion
choose w directoryPart candidates escape =
  Completion (wStart w) $ case sorted of
    [] -> Right []
    [(name, isDir)] -> Left (render (directoryPart ++ name) ++ (if isDir then "/" else " "))
    _
      | length common > length typed && typed `isPrefixOf` common -> Left (render (directoryPart ++ common))
      | otherwise -> Right [if isDir then name ++ "/" else name | (name, isDir) <- sorted]
  where
    sorted = map head (groupBy ((==) `on` fst) (sortOn fst candidates))
    typed = drop (length directoryPart) (wText w)
    -- In sorted order the first and last names differ the most, so what they share,
    -- everything in between shares too.
    common = map fst (takeWhile (uncurry (==)) (zip (fst (head sorted)) (fst (last sorted))))
    render text = if escape then concatMap (\c -> if c `elem` charsToEscape then ['\\', c] else [c]) text else text

completeLine :: Shell -> String -> Int -> IO Completion
completeLine sh line cursor = do
  let w = scanWord (take cursor line)
      inCommandPosition = null (wEarlier w) && not (wAfterRedirection w)
      script = if inCommandPosition || wAfterRedirection w then Nothing else lookup (head (wEarlier w)) (shScripts sh)
  env <- getEnvironment
  if inCommandPosition && '/' `notElem` wText w
    then do
      dirs <- pathDirectories
      found <- fmap concat . forM dirs $ \dir -> do
        entries <- listDirectory dir `catch` \(_ :: IOException) -> return [] -- PATH often has missing dirs
        filterM (isExecutableFile . (dir </>)) (filter (wText w `isPrefixOf`) entries)
      let names = nub (found ++ filter (wText w `isPrefixOf`) builtinNames)
      return (choose w "" [(n, False) | n <- names] True)
    else case script of
      Just path -> do
        -- bash's calling convention: the command, the word being completed and the word
        -- before it. For `git <TAB>` the word before it is `git` itself.
        let spec = (proc path [head (wEarlier w), wText w, last (wEarlier w)])
              { cwd = Just (shCwd sh)
              , env = Just (("COMP_LINE", line) : ("COMP_POINT", show (utf8Length (take cursor line))) : filter ((`notElem` ["COMP_LINE", "COMP_POINT"]) . fst) env)
              }
        output <- (\(_, out, _) -> out) <$> readCreateProcessWithExitCode spec "" `catch` \(_ :: IOException) -> return (ExitFailure 1, "", "")
        -- Scripts answer with exact text, so it goes in as is.
        return (choose w "" [(l, False) | l <- lines (filter (/= '\r') output), not (all isSpace l)] False)
      Nothing -> do
        let (directoryPart, prefix) = splitLast (wText w)
            directory = case (directoryPart, variable sh env "HOME") of
              ('~' : '/' : rest, Just home) -> home </> rest
              _ -> resolvePath sh (if null directoryPart then "." else directoryPart)
        entries <- listDirectory directory `catch` \(_ :: IOException) -> return []
        candidates <- forM (filter (prefix `isPrefixOf`) entries) $ \name -> do
          isDir <- doesDirectoryExist (directory </> name)
          return (name, isDir)
        return (choose w directoryPart candidates True)
  where
    splitLast text = case break (== '/') (reverse text) of
      (_, []) -> ("", text)
      (afterSlash, rest) -> (reverse rest, reverse afterSlash)
    utf8Length = sum . map (\c -> let n = ord c in if n < 0x80 then 1 else if n < 0x800 then 2 else if n < 0x10000 then 3 else 4 :: Int)

-- | One byte from stdin (which is in binary mode), or Nothing at end of input.
readByte :: IO (Maybe Int)
readByte = (Just . ord <$> hGetChar stdin) `catch` \e -> if isEOFError e then return Nothing else throwIO e

-- | Non-ASCII characters arrive as several bytes, and the first says how many follow.
readCharacter :: Int -> IO Char
readCharacter first = do
  let (extra, initial)
        | first >= 0xF0 = (3, first .&. 0x07)
        | first >= 0xE0 = (2, first .&. 0x0F)
        | first >= 0xC0 = (1, first .&. 0x1F)
        | otherwise = (0, first)
  rest <- replicateM extra readByte
  let value = foldl (\acc b -> (acc `shiftL` 6) .|. (b .&. 0x3F)) initial (map (fromMaybe 0x80) rest)
  return (if value > 0x10FFFF then '\xFFFD' else chr value)

moveLeft :: Int -> String
moveLeft 0 = ""
moveLeft n = "\ESC[" ++ show n ++ "D"

data Editor = Editor {edLine :: String, edCursor :: Int}

-- | The next line, or Nothing at end of input. Raw-ish mode only applies to a terminal.
readLine :: ShellRef -> String -> IO (Maybe String)
readLine ref prompt = do
  interactive <- hIsTerminalDevice stdin
  -- Go raw before showing the prompt, so nothing typed straight away gets echoed by
  -- the terminal behind our back.
  when interactive $ hSetBuffering stdin NoBuffering >> hSetEcho stdin False
  say stdout prompt
  entries <- shHistory <$> readIORef ref
  result <- edit entries (Editor "" 0) (length entries) "" False
  when interactive $ hSetEcho stdin True >> hSetBuffering stdin LineBuffering
  return result
  where
    redraw e = say stdout ("\r\ESC[K" ++ prompt ++ edLine e ++ moveLeft (length (edLine e) - edCursor e))
    replaceLine text = do
      let e = Editor text (length text)
      redraw e
      return e
    moveTo e position = do
      say stdout $
        if position < edCursor e
          then moveLeft (edCursor e - position)
          else if position > edCursor e then "\ESC[" ++ show (position - edCursor e) ++ "C" else ""
      return e {edCursor = position}
    deleteAt e i = do
      let (before, after) = splitAt i (edLine e)
          rest = drop 1 after
      say stdout ((if i < edCursor e then "\b" else "") ++ rest ++ " " ++ moveLeft (length rest + 1))
      return (Editor (before ++ rest) i)

    -- Ctrl-C with the terminal's ISIG still on arrives as an exception, not a byte.
    nextKey = (Right <$> readByte) `catch` \case
      UserInterrupt -> return (Left ())
      e -> throwIO e

    edit entries e position unfinished previousWasTab =
      nextKey >>= \case
        Left () -> ctrlC
        Right Nothing -> return (if null (edLine e) then Nothing else Just (edLine e))
        Right (Just key) -> handle key
      where
        loop e' position' unfinished' = edit entries e' position' unfinished' False
        again e' = loop e' position unfinished
        ctrlC = do
          say stdout ("^C\n" ++ prompt)
          loop (Editor "" 0) (length entries) ""
        handle key
          | key == 10 || key == 13 = say stdout "\n" >> return (Just (edLine e))
          | key == 9 = do
              sh <- readIORef ref
              completion <- completeLine sh (edLine e) (edCursor e)
              e' <- case cpResult completion of
                Left replacement -> do
                  let start = cpStart completion
                      line' = take start (edLine e) ++ replacement ++ drop (edCursor e) (edLine e)
                      e'' = Editor line' (start + length replacement)
                  redraw e''
                  return e''
                Right choices
                  | previousWasTab && not (null choices) -> do
                      say stdout ("\n" ++ joinWith "  " choices ++ "\n")
                      redraw e
                      return e
                  | otherwise -> say stdout "\a" >> return e
              edit entries e' position unfinished True
          | key == 8 || key == 127 = if edCursor e > 0 then deleteAt e (edCursor e - 1) >>= again else again e
          | key == 27 = do
              bracket' <- readByte
              code <- if bracket' == Just 91 then readByte else return Nothing
              case chr <$> code of
                Just 'A' | position > 0 -> do
                  let unfinished' = if position == length entries then edLine e else unfinished
                  e' <- replaceLine (entries !! (position - 1))
                  loop e' (position - 1) unfinished'
                Just 'B' | position < length entries -> do
                  e' <- replaceLine (if position + 1 == length entries then unfinished else entries !! (position + 1))
                  loop e' (position + 1) unfinished
                Just 'C' -> moveTo e (min (edCursor e + 1) (length (edLine e))) >>= again
                Just 'D' -> moveTo e (max (edCursor e - 1) 0) >>= again
                Just 'H' -> moveTo e 0 >>= again
                Just 'F' -> moveTo e (length (edLine e)) >>= again
                Just '3' -> do
                  _ <- readByte -- the ~ that ends the Delete key's sequence
                  if edCursor e < length (edLine e) then deleteAt e (edCursor e) >>= again else again e
                _ -> again e
          | key == 1 = moveTo e 0 >>= again
          | key == 5 = moveTo e (length (edLine e)) >>= again
          | key == 21 = do
              let e' = Editor (drop (edCursor e) (edLine e)) 0
              redraw e'
              again e'
          | key == 3 = ctrlC
          | key == 4 =
              if null (edLine e)
                then say stdout "\n" >> return Nothing
                else if edCursor e < length (edLine e) then deleteAt e (edCursor e) >>= again else again e
          | key >= 0x20 = do
              c <- readCharacter key
              let (before, after) = splitAt (edCursor e) (edLine e)
              say stdout (c : after ++ moveLeft (length after))
              again (Editor (before ++ [c] ++ after) (edCursor e + 1))
          | otherwise = again e

execute :: ShellRef -> String -> IO ()
execute ref line = do
  sh <- readIORef ref
  env <- getEnvironment
  case parseLine (variable sh env) line of
    Left token -> say stderr ("syntax error near unexpected token `" ++ token ++ "'\n")
    Right (ParsedLine [] _) -> return ()
    Right (ParsedLine commands background) -> do
      pipeline <- startPipeline ref commands background
      if background
        then do
          pid <- case plProcesses pipeline of
            [] -> return Nothing
            phs -> getPid (last phs)
          jobs <- shJobs <$> readIORef ref
          let number = if null jobs then 1 else jNumber (last jobs) + 1 -- numbers free up as jobs finish
              command = trimEnd (dropWhileEnd' (== '&') (trimEnd (dropWhile isSpace line)))
          modifyIORef ref (\s -> s {shJobs = shJobs s ++ [Job number pipeline command]})
          say stdout ("[" ++ show number ++ "] " ++ maybe "0" show pid ++ "\n")
          plRelease pipeline
        else waitPipeline pipeline
  where
    trimEnd = reverse . dropWhile isSpace . reverse
    dropWhileEnd' p = reverse . dropWhile' p . reverse
    dropWhile' p (c : cs) | p c = cs -- only the one trailing &
    dropWhile' _ cs = cs

loop :: ShellRef -> IO ()
loop ref = do
  reportJobs ref stdout False
  line <- readLine ref "$ "
  case line of
    Nothing -> return ()
    Just text
      | all isSpace text -> loop ref
      | otherwise -> do
          modifyIORef ref (\s -> s {shHistory = shHistory s ++ [text]})
          execute ref text `catch` \case
            UserInterrupt -> return ()
            e -> throwIO e
          done <- isJust . shExit <$> readIORef ref
          unless done (loop ref)

main :: IO ()
main = do
  hSetBuffering stdout NoBuffering
  hSetEncoding stdout utf8
  hSetEncoding stderr utf8
  hSetBinaryMode stdin True -- the editor reads bytes and decodes UTF-8 itself
  cwd' <- getCurrentDirectory
  let initial = Shell cwd' [] [] [] 0 [] Nothing
  ref <- newIORef initial
  histfile <- lookupEnv "HISTFILE"
  forM_ histfile $ \file -> do
    let path = resolvePath initial file
    entries <- (filter (not . all isSpace) . lines <$> readFile' path) `catch` \(_ :: IOException) -> return []
    modifyIORef ref (\s -> s {shHistory = entries, shSaved = length entries})
  loop ref
  forM_ histfile $ \file -> do
    sh <- readIORef ref
    appendUnsaved ref (resolvePath sh file) `catch` \(_ :: IOException) -> return ()
  status <- fromMaybe 0 . shExit <$> readIORef ref
  exitWith (if status == 0 then ExitSuccess else ExitFailure status)
