import type { Args } from "../args.ts";
import { Blocked } from "../blocking.ts";
import type { Client } from "../client.ts";
import { parseInt32, parseLong } from "../numbers.ts";
import * as resp from "../resp.ts";
import type { Handlers } from "./types.ts";

const REPLICATION_ID = "8371b4fb1155b71f4a04d3e1bc3e18c4a990aeeb";

// A snapshot of an empty database, sent to every new replica. Taken from real Redis 7.2.
const EMPTY_SNAPSHOT = Buffer.from(
  "UkVESVMwMDEx+glyZWRpcy12ZXIFNy4yLjD6CnJlZGlzLWJpdHPAQPoFY3RpbWXCbQi8ZfoIdXNlZC1tZW3CsMQQAPoIYW9mLWJhc2XAAP/wbjv+wP9aog==",
  "base64",
);

const GET_ACK = resp.bulkArray(["REPLCONF", "GETACK", "*"]);

/** The master's side of replication: handshakes, forwarding writes, and WAIT. */
export class Replication {
  private readonly isReplica: boolean;
  private readonly replicas: Client[] = [];

  /** How many bytes we've streamed to replicas since starting up. */
  private offset = 0;

  constructor(isReplica: boolean) {
    this.isReplica = isReplica;
  }

  register(handlers: Handlers): void {
    handlers.set("REPLCONF", (client, args) => {
      if (args.str(1).toUpperCase() === "ACK") {
        // A replica answering our GETACK. A WAIT might be waiting for exactly this.
        client.acknowledgedOffset = parseLong(args.str(2));
        return null;
      }
      return resp.OK; // listening-port and capa are only informational
    });
    // We always do a full resync: say so, then send the whole (empty) snapshot.
    handlers.set("PSYNC", (client) => {
      this.replicas.push(client);
      return Buffer.concat([
        resp.simple(`FULLRESYNC ${REPLICATION_ID} ${this.offset}`),
        resp.bytes(`$${EMPTY_SNAPSHOT.length}\r\n`),
        EMPTY_SNAPSHOT,
      ]);
    });
    handlers.set("WAIT", (_client, args) => this.waitForReplicas(args));
  }

  info(): string {
    return "# Replication\r\n"
      + `role:${this.isReplica ? "slave" : "master"}\r\n`
      + `connected_slaves:${this.replicas.length}\r\n`
      + `master_replid:${REPLICATION_ID}\r\n`
      + `master_repl_offset:${this.offset}\r\n`;
  }

  propagate(command: readonly Buffer[]): void {
    if (this.replicas.length === 0) {
      return;
    }
    const encoded = resp.bulkArray(command);
    for (const replica of this.replicas) {
      replica.send(encoded);
    }
    this.offset += encoded.length;
  }

  forget(client: Client): void {
    const index = this.replicas.indexOf(client);
    if (index >= 0) {
      this.replicas.splice(index, 1);
    }
  }

  /** WAIT numreplicas timeout: how many replicas have everything we've sent so far? */
  private waitForReplicas(args: Args): Buffer | Blocked {
    const wanted = parseInt32(args.str(1));
    const timeoutMs = parseLong(args.str(2));

    // Nothing's been written yet, so every replica is trivially up to date.
    if (this.offset === 0 || this.replicas.length === 0) {
      return resp.integer(this.replicas.length);
    }

    const target = this.offset;
    for (const replica of this.replicas) {
      replica.send(GET_ACK);
    }
    this.offset += GET_ACK.length;

    const caughtUp = (): number => this.replicas.filter((r) => r.acknowledgedOffset >= target).length;
    const attempt = (): Buffer | null => (caughtUp() >= wanted ? resp.integer(caughtUp()) : null);
    const now = attempt();
    if (now !== null || timeoutMs < 0) {
      return now ?? resp.integer(caughtUp());
    }
    return new Blocked(attempt, () => resp.integer(caughtUp()), timeoutMs === 0 ? null : timeoutMs);
  }
}

export function isGetAck(args: Args): boolean {
  return args.length >= 2 && args.name === "REPLCONF" && args.str(1).toUpperCase() === "GETACK";
}
