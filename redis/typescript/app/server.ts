import * as net from "node:net";
import { Args } from "./args.ts";
import { Blocked } from "./blocking.ts";
import { Client } from "./client.ts";
import type { Commands } from "./commands/router.ts";
import type { Reply } from "./commands/types.ts";

/**
 * Accepts connections. Everything runs on the one event loop, so commands from
 * different clients never interleave, and blocking commands just park the client
 * until a later command (or a timer) lets them finish.
 */
export class Server {
  private readonly commands: Commands;

  constructor(commands: Commands) {
    this.commands = commands;
  }

  listen(port: number, onListening: () => void): void {
    const server = net.createServer((socket) => this.serve(socket));
    server.on("error", (error) => {
      console.error(`Server error: ${error.message}`);
      process.exit(1);
    });
    server.listen(port, onListening);
  }

  private serve(socket: net.Socket): void {
    socket.setNoDelay(true);
    const client = new Client(socket, this.commands.acl.passwordlessLogin);
    socket.on("data", (chunk: Buffer) => {
      client.parser.feed(chunk);
      this.process(client, socket);
    });
    const close = (): void => {
      if (!client.closed) {
        // A client vanishing mid-command is routine. Just let it go.
        client.closed = true;
        this.commands.disconnected(client);
      }
    };
    socket.on("error", close);
    socket.on("close", close);
  }

  /** Runs every complete command that has arrived, unless a blocking one is still waiting. */
  private process(client: Client, socket: net.Socket): void {
    while (!client.blocked && !client.closed) {
      let reply: Reply;
      try {
        const parsed = client.parser.nextCommand();
        if (parsed === undefined) {
          return;
        }
        if (parsed.value.length === 0) {
          continue;
        }
        reply = this.commands.handle(client, new Args(parsed.value));
      } catch (error) {
        // Bad protocol, or a bug in a command: like Redis, drop the connection.
        console.error(`Closing connection: ${error instanceof Error ? error.message : String(error)}`);
        socket.destroy();
        return;
      }

      if (reply instanceof Blocked) {
        client.blocked = true;
        this.commands.waiters.park(client, reply, (late) => {
          client.send(late);
          client.blocked = false;
          // Carry on with anything they sent while waiting, once the current work is done.
          setImmediate(() => this.process(client, socket));
        });
      } else if (reply !== null) {
        client.send(reply);
      }
      this.commands.waiters.wake();
    }
  }
}
