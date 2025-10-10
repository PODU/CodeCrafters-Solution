import type { WireReader } from "./wire.ts";

export const ApiKey = {
  PRODUCE: 0,
  FETCH: 1,
  API_VERSIONS: 18,
  DESCRIBE_TOPIC_PARTITIONS: 75,
} as const;

/** Every request starts with this header (version 2), then the API's own body. */
export interface Request {
  apiKey: number;
  apiVersion: number;
  correlationId: number;
  clientId: string | null;
  body: WireReader;
}
