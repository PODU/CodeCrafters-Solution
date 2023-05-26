module Main (main) where

import Control.Concurrent.MVar (newMVar)
import Control.Concurrent.STM (newTVarIO)
import Data.IORef (newIORef)
import qualified Data.ByteString.Char8 as BC
import qualified Data.Map.Strict as M
import Redis.Commands (restorePersistedData)
import Redis.Config (configFromArgs, configGet)
import Redis.Server (runServer)
import Redis.Sys (currentDirectory)
import Redis.Types
import System.Environment (getArgs)
import System.IO (BufferMode (NoBuffering), hSetBuffering, stderr, stdout)

main :: IO ()
main = do
  hSetBuffering stdout NoBuffering
  hSetBuffering stderr NoBuffering
  cwd <- currentDirectory
  config <- configFromArgs cwd <$> getArgs
  env <-
    Env config
      <$> newMVar ()
      <*> newTVarIO 0
      <*> newIORef M.empty
      <*> newIORef M.empty
      <*> newIORef M.empty
      <*> newIORef M.empty
      <*> newIORef 1
      <*> newIORef M.empty
      -- Out of the box the default user needs no password, so everyone gets in.
      <*> newIORef (M.singleton (BC.pack "default") (User True []))
      <*> newIORef []
      <*> newIORef 0
      <*> pure (configGet config "replicaof" /= Nothing)
      <*> newIORef Nothing
      <*> newIORef False
  restorePersistedData env
  runServer env
