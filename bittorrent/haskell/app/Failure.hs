-- | The one exception type the client throws on purpose, for anything that
-- should end up as an "Error: ..." line rather than a crash.
module Failure
  ( Failure (..)
  , failure
  , orFail
  , attempt
  , utf8String
  ) where

import Control.Exception (Exception (..), Handler (..), IOException, catches, throwIO)
import qualified Data.ByteString as B
import qualified Data.Text as T
import Data.Text.Encoding (decodeUtf8With)
import Data.Text.Encoding.Error (lenientDecode)

newtype Failure = Failure String
  deriving (Show)

instance Exception Failure where
  displayException (Failure message) = message

failure :: String -> IO a
failure = throwIO . Failure

orFail :: Either String a -> IO a
orFail = either failure pure

-- | Runs a network action, turning the failures we expect from peers into a message.
attempt :: IO a -> IO (Either String a)
attempt action =
  (Right <$> action)
    `catches` [ Handler (\(Failure message) -> pure (Left message))
              , Handler (\e -> pure (Left (displayException (e :: IOException))))
              ]

-- | Reads bytes as UTF-8, swapping anything invalid for U+FFFD.
utf8String :: B.ByteString -> String
utf8String = T.unpack . decodeUtf8With lenientDecode
