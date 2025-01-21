-- | Every request starts with a header (version 2), then the API's own body.
module Request
  ( Request (..)
  , apiProduce
  , apiFetch
  , apiVersions
  , apiDescribeTopicPartitions
  , parseRequest
  ) where

import Data.ByteString (ByteString)
import Data.Int (Int16, Int32)

import qualified WireReader as R

apiProduce, apiFetch, apiVersions, apiDescribeTopicPartitions :: Int16
apiProduce = 0
apiFetch = 1
apiVersions = 18
apiDescribeTopicPartitions = 75

data Request = Request
  { apiKey :: Int16
  , apiVersion :: Int16
  , correlationId :: Int32
  , clientId :: Maybe ByteString
  , requestBody :: ByteString
  }

parseRequest :: ByteString -> Either String Request
parseRequest = R.evalReader $ do
  key <- R.int16
  version <- R.int16
  correlation <- R.int32
  client <- R.nullableString
  R.skipTaggedFields
  Request key version correlation client <$> R.remaining
