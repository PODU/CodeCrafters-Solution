-- | CLI entry point: <program> tokenize|parse|evaluate|run <file>.
module Main (main) where

import Control.Exception (IOException, try)
import qualified Data.ByteString as B
import qualified Data.IntMap.Strict as IM
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import qualified Data.Text.Encoding.Error as TEE
import System.Environment (getArgs)
import System.Exit (ExitCode (..), exitWith)
import System.IO
  ( BufferMode (..)
  , Handle
  , hFlush
  , hPutStrLn
  , hSetBuffering
  , hSetEncoding
  , hSetNewlineMode
  , noNewlineTranslation
  , stderr
  , stdout
  , utf8
  )

import Lox.AstPrinter (printExpr)
import Lox.Interpreter (evaluateExpr, executeProgram, newInterpreter)
import Lox.Numbers (compact, literal)
import Lox.Parser (parseExpression, parseProgram)
import Lox.Resolver (resolveProgram)
import Lox.Scanner (scanTokens)
import Lox.Token
import Lox.Value (RuntimeError (..), Value (..), stringify)

-- Same exit codes as the book's jlox, which got them from sysexits.h.
syntaxError, runtimeError :: Int
syntaxError = 65
runtimeError = 70

main :: IO ()
main = do
  setupHandle stdout
  setupHandle stderr
  -- stdout is buffered and flushed once at the end, after any error has been printed.
  hSetBuffering stdout (BlockBuffering Nothing)
  args <- getArgs
  case args of
    (command : path : _) -> do
      contents <- try (B.readFile path)
      case contents of
        Left err -> do
          hPutStrLn stderr ("Error reading file: " ++ show (err :: IOException))
          finish 1
        Right bytes -> do
          let source = T.unpack (TE.decodeUtf8With TEE.lenientDecode bytes)
          code <- runCommand command source
          finish code
    _ -> do
      hPutStrLn stderr "Usage: ./your_program.sh tokenize|parse|evaluate|run <filename>"
      finish 1

setupHandle :: Handle -> IO ()
setupHandle h = do
  hSetEncoding h utf8
  hSetNewlineMode h noNewlineTranslation

finish :: Int -> IO ()
finish code = do
  hFlush stdout
  hFlush stderr
  exitWith (if code == 0 then ExitSuccess else ExitFailure code)

runCommand :: String -> String -> IO Int
runCommand command source = case command of
  "tokenize" -> tokenize source
  "parse" -> parse source
  "evaluate" -> evaluate source
  "run" -> run source
  _ -> do
    hPutStrLn stderr ("Unknown command: " ++ command)
    return 1

reportAll :: [String] -> IO ()
reportAll = mapM_ (hPutStrLn stderr)

reportRuntimeError :: RuntimeError -> IO ()
reportRuntimeError (RuntimeError tok message) =
  hPutStrLn stderr (message ++ "\n[line " ++ show (tokLine tok) ++ "]")

tokenize :: String -> IO Int
tokenize source = do
  let (tokens, errs) = scanTokens source
  reportAll errs
  mapM_ (putStrLn . describeToken) tokens
  return (if null errs then 0 else syntaxError)

-- | "TYPE LEXEME LITERAL", where the literal is a string's contents, a number in
-- literal format, or null.
describeToken :: Token -> String
describeToken tok = show (tokType tok) ++ " " ++ tokLexeme tok ++ " " ++ lit
  where
    lit = case tokLiteral tok of
      TNone -> "null"
      TString s -> s
      TNumber n -> literal n

parse :: String -> IO Int
parse source = do
  let (tokens, scanErrs) = scanTokens source
      (result, parseErrs) = parseExpression tokens
      errs = scanErrs ++ parseErrs
  reportAll errs
  case result of
    Just expr | null errs -> do
      putStrLn (printExpr expr)
      return 0
    _ -> return syntaxError

evaluate :: String -> IO Int
evaluate source = do
  let (tokens, scanErrs) = scanTokens source
      (result, parseErrs) = parseExpression tokens
      errs = scanErrs ++ parseErrs
  reportAll errs
  case result of
    Just expr | null errs -> do
      interp <- newInterpreter IM.empty
      outcome <- try (evaluateExpr interp expr)
      case outcome of
        Left err -> do
          reportRuntimeError err
          return runtimeError
        Right value -> do
          putStrLn (formatResult value)
          return 0
    _ -> return syntaxError
  where
    formatResult (VNum n) = compact n
    formatResult value = stringify value

run :: String -> IO Int
run source = do
  let (tokens, scanErrs) = scanTokens source
      (program, parseErrs) = parseProgram tokens
      errs = scanErrs ++ parseErrs
  reportAll errs
  if not (null errs)
    then return syntaxError
    else do
      let (locals, resolveErrs) = resolveProgram program
      reportAll resolveErrs
      if not (null resolveErrs)
        then return syntaxError
        else do
          interp <- newInterpreter locals
          outcome <- try (executeProgram interp program)
          case outcome of
            Left err -> do
              -- Whatever the program printed before failing still belongs on screen first.
              hFlush stdout
              reportRuntimeError err
              return runtimeError
            Right () -> return 0
