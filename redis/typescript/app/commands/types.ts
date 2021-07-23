import type { Args } from "../args.ts";
import type { Blocked } from "../blocking.ts";
import type { Client } from "../client.ts";

/** An encoded reply, null when nothing should be sent back, or Blocked to wait. */
export type Reply = Buffer | null | Blocked;

export type Handler = (client: Client, args: Args) => Reply;

export type Handlers = Map<string, Handler>;

export type WriteLog = (command: readonly Buffer[]) => void;
