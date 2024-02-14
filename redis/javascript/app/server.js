"use strict";
// Accepts connections and feeds each one's commands to Commands, one at a time.

const net = require("net");
const { Block } = require("./block");
const { Client } = require("./client");
const { parseCommand } = require("./parser");

class Server {
  constructor(config, commands) {
    this.config = config;
    this.commands = commands;
  }

  listen(onListening) {
    const server = net.createServer((socket) => this.serve(socket));
    server.on("error", (e) => {
      console.error(`Server error: ${e.message}`);
      process.exit(1);
    });
    server.listen(this.config.port, onListening);
  }

  serve(socket) {
    socket.setNoDelay(true);
    const client = new Client(socket, this.commands.acl.passwordlessLogin());
    let pending = Buffer.alloc(0);

    const pump = () => {
      while (client.blocked === null && !socket.destroyed) {
        let parsed;
        try {
          parsed = parseCommand(pending, 0);
        } catch (e) {
          // Garbage on the wire. Real Redis hangs up too.
          socket.destroy();
          return;
        }
        if (parsed === null) {
          return;
        }
        pending = pending.subarray(parsed.end);
        if (parsed.args.length === 0) {
          continue;
        }
        let reply;
        try {
          reply = this.commands.handle(client, parsed.args);
        } catch (e) {
          console.error(`Error running ${parsed.args[0]}: ${e.stack}`);
          socket.destroy();
          return;
        }
        if (reply instanceof Block) {
          this.commands.block(client, reply);
        } else if (reply !== null) {
          client.send(reply);
        }
        this.commands.serveBlocked();
      }
    };
    client.resume = pump;

    socket.on("data", (chunk) => {
      pending = pending.length === 0 ? chunk : Buffer.concat([pending, chunk]);
      pump();
    });
    // A client vanishing mid-command is routine. Just let it go.
    socket.on("error", () => {});
    socket.on("close", () => this.commands.disconnected(client));
  }
}

module.exports = { Server };
