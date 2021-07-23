import * as net from "node:net";
import { Args } from "./args.ts";
import { Client } from "./client.ts";
import { isGetAck } from "./commands/replication.ts";
import type { Commands } from "./commands/router.ts";
import { bulkArray } from "./resp.ts";

/** The replica's side: connect to the master, do the handshake, then apply whatever it sends. */
export function followMaster(host: string, port: number, ourPort: number, commands: Commands): void {
  const socket = net.connect(port, host);
  socket.setNoDelay(true);
  const master = new Client(socket, true);
  const parser = master.parser;

  // Each step waits for the master's one-line answer before moving on.
  const handshake: string[][] = [
    ["PING"],
    ["REPLCONF", "listening-port", String(ourPort)],
    ["REPLCONF", "capa", "psync2"],
    ["PSYNC", "?", "-1"],
  ];
  let answered = 0;
  let synced = false;
  /** Bytes of commands from the master processed since the snapshot. */
  let processed = 0;

  const send = (words: string[]): void => {
    socket.write(bulkArray(words));
  };

  socket.on("connect", () => send(handshake[0]!));

  socket.on("data", (chunk: Buffer) => {
    parser.feed(chunk);
    try {
      // The snapshot and the first commands can arrive in the same packet, so keep going.
      while (answered < handshake.length) {
        if (parser.nextLine() === undefined) {
          return;
        }
        answered++;
        if (answered < handshake.length) {
          send(handshake[answered]!);
        }
      }
      if (!synced) {
        const snapshot = parser.nextSnapshot(); // after the +FULLRESYNC <id> <offset> line
        if (snapshot === undefined) {
          return;
        }
        commands.loadSnapshot(snapshot.value);
        synced = true;
      }
      // From here on the master streams its writes. We apply them without replying,
      // except to GETACK, which asks how many bytes we've processed so far.
      for (let parsed = parser.nextCommand(); parsed !== undefined; parsed = parser.nextCommand()) {
        const args = new Args(parsed.value);
        if (isGetAck(args)) {
          // The answer leaves out this GETACK itself, which is still being processed.
          master.send(bulkArray(["REPLCONF", "ACK", String(processed)]));
        } else if (args.length > 0) {
          commands.executeFromMaster(master, args);
        }
        processed += parsed.size;
        commands.waiters.wake();
      }
    } catch (error) {
      console.log(`Lost the connection to the master: ${error instanceof Error ? error.message : String(error)}`);
      socket.destroy();
    }
  });

  socket.on("error", (error) => {
    console.log(`Lost the connection to the master: ${error.message}`);
  });
  socket.on("close", () => {
    master.closed = true;
  });
}
