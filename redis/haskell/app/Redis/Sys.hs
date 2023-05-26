{-# LANGUAGE ForeignFunctionInterface #-}

-- | The few POSIX calls we need that base doesn't wrap (the starter has no
-- `directory` or `unix` package): the working directory, mkdir -p and fsync.
module Redis.Sys
  ( currentDirectory
  , createDirectories
  , fsyncHandle
  , joinPath
  ) where

import Control.Monad (void)
import Foreign.C.String (CString, peekCString, withCString)
import Foreign.C.Types (CInt (..), CSize (..))
import Foreign.Marshal.Alloc (allocaBytes)
import Foreign.Ptr (nullPtr)
import GHC.IO.FD (FD (..))
import GHC.IO.Handle.FD (handleToFd)
import System.IO (Handle, hFlush)
import System.Posix.Types (CMode (..))

foreign import ccall unsafe "getcwd" c_getcwd :: CString -> CSize -> IO CString

foreign import ccall unsafe "mkdir" c_mkdir :: CString -> CMode -> IO CInt

foreign import ccall safe "fsync" c_fsync :: CInt -> IO CInt

-- | The absolute path we were started in.
currentDirectory :: IO FilePath
currentDirectory = allocaBytes 4096 $ \buf -> do
  r <- c_getcwd buf 4096
  if r == nullPtr then pure "." else peekCString buf

-- | Like mkdir -p: every missing directory along the path. Errors (mostly
-- "already exists") are ignored; opening the files later will report real ones.
createDirectories :: FilePath -> IO ()
createDirectories path = mapM_ mk prefixes
  where
    slashes = [i | (i, ch) <- zip [0 :: Int ..] path, ch == '/', i > 0]
    prefixes = map (`take` path) (slashes ++ [length path])
    mk p = withCString p $ \cs -> void (c_mkdir cs 0o755)

-- | Flushes the handle and asks the kernel to put the file on disk.
fsyncHandle :: Handle -> IO ()
fsyncHandle h = do
  hFlush h
  fd <- handleToFd h
  void (c_fsync (fdFD fd))

-- | dir/name, like Java's Path.of(dir, name).
joinPath :: FilePath -> FilePath -> FilePath
joinPath dir name
  | null dir = name
  | last dir == '/' = dir ++ name
  | otherwise = dir ++ "/" ++ name
