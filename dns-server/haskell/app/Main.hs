module Main (main) where

import Control.Exception (IOException, catch)
import Control.Monad (guard)
import Data.Maybe (fromMaybe)
import Forwarder (newForwarder)
import Network.Socket (HostName, PortNumber)
import Server (serve)
import System.Environment (getArgs, lookupEnv)
import System.Exit (exitFailure)
import System.IO (hPutStrLn, stderr)
import Text.Read (readMaybe)

defaultPort :: Int
defaultPort = 2053

-- | ./your_program.sh [--resolver <ip>:<port>]
main :: IO ()
main = do
  args <- getArgs
  resolver <- maybe usage pure (parseArgs args)
  -- PORT lets several servers run side by side when testing locally. The tester never sets it.
  port <- fromMaybe defaultPort . (>>= readMaybe) <$> lookupEnv "PORT"
  forwarder <- traverse (uncurry newForwarder) resolver `catch` unresolvable
  serve forwarder port `catch` stopped
  where
    usage = hPutStrLn stderr "usage: ./your_program.sh [--resolver <ip>:<port>]" >> exitFailure

    unresolvable :: IOException -> IO a
    unresolvable err = hPutStrLn stderr ("Couldn't look up the resolver: " ++ show err) >> exitFailure

    stopped :: IOException -> IO ()
    stopped err = hPutStrLn stderr ("Server stopped: " ++ show err) >> exitFailure

-- | The --resolver address, if one was given. Nothing if the arguments make no sense.
parseArgs :: [String] -> Maybe (Maybe (HostName, PortNumber))
parseArgs = go Nothing
  where
    go resolver [] = Just resolver
    go _ ("--resolver" : address : rest) = parseAddress address >>= \parsed -> go (Just parsed) rest
    go _ _ = Nothing

-- | "1.2.3.4:53". The port is split off at the last colon, and is 53 if there isn't one.
parseAddress :: String -> Maybe (HostName, PortNumber)
parseAddress address = case break (== ':') (reverse address) of
  (_, []) -> Just (address, 53)
  (reversedPort, _ : reversedHost) -> do
    port <- readMaybe (reverse reversedPort) :: Maybe Integer
    guard (port >= 0 && port <= 65535)
    pure (reverse reversedHost, fromIntegral port)
