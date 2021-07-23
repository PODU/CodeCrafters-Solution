import type { Socket } from "node:net";
import type { Args } from "./args.ts";
import { RespParser } from "./parser.ts";

export class Client {
  /** Null for internal work like replaying the AOF, where nobody's listening. */
  private readonly socket: Socket | null;
  readonly parser = new RespParser();

  authenticated: boolean;
  username = "default";

  /** Commands waiting for EXEC. Null when we're not inside MULTI. */
  queued: Args[] | null = null;

  /** Set when something sent during MULTI couldn't be queued, which dooms the EXEC. */
  transactionRejected = false;

  /** Key to the version it had when WATCH was called. */
  readonly watched = new Map<string, number>();

  readonly channels = new Set<string>();

  /** For a replica connected to us: how far into our stream it says it has got. */
  acknowledgedOffset = 0;

  /** True while a blocking command (BLPOP, XREAD BLOCK, WAIT) is waiting. Later input waits too. */
  blocked = false;

  closed = false;

  constructor(socket: Socket | null, authenticated: boolean) {
    this.socket = socket;
    this.authenticated = authenticated;
  }

  get inTransaction(): boolean {
    return this.queued !== null;
  }

  get isSubscribed(): boolean {
    return this.channels.size > 0;
  }

  send(data: Buffer): void {
    if (this.socket !== null && !this.closed && this.socket.writable) {
      this.socket.write(data);
    }
  }
}
