-- | Startup settings. Every --name value pair lands here and can be read back
-- with CONFIG GET.
module Redis.Config
  ( Config
  , configFromArgs
  , configGet
  , configPort
  , appendOnly
  ) where

import Data.Char (toLower)
import Data.List (isPrefixOf)
import qualified Data.Map.Strict as M

type Config = M.Map String String

-- | Defaults first, then the arguments, taken two at a time.
configFromArgs :: FilePath -> [String] -> Config
configFromArgs cwd = go defaults
  where
    defaults =
      M.fromList
        [ ("port", "6379")
        , ("dir", cwd)
        , ("dbfilename", "dump.rdb")
        , ("appendonly", "no")
        , ("appenddirname", "appendonlydir")
        , ("appendfilename", "appendonly.aof")
        , ("appendfsync", "everysec")
        ]
    go m (name : value : rest)
      | "--" `isPrefixOf` name = go (M.insert (map toLower (drop 2 name)) value m) rest
      | otherwise = go m rest
    go m _ = m

-- | Nothing for settings we've never heard of.
configGet :: Config -> String -> Maybe String
configGet cfg name = M.lookup (map toLower name) cfg

configPort :: Config -> Int
configPort cfg = case reads (M.findWithDefault "6379" "port" cfg) of
  [(n, "")] -> n
  _ -> 6379

appendOnly :: Config -> Bool
appendOnly cfg = fmap (map toLower) (M.lookup "appendonly" cfg) == Just "yes"
