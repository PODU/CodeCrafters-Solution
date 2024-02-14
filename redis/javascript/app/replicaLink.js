"use strict";
// The replica's side: connect to the master, do the handshake, then apply whatever it sends.

const net = require("net");
const resp = require("./resp");
const { Client } = require("./client");
const { isGetAck } = require("./replication");
const { parseCommand, readLine } = require("./parser");

/** Lets the handshake be written as straight-line code: await a line, await some bytes. */
class SocketReader {
  constructor(socket) {
    this.buffer = Buffer.alloc(0);
    this.closed = false;
    this.waiter = null;
    socket.on("data", (chunk) => {
      this.buffer = this.buffer.length === 0 ? chunk : Buffer.concat([this.buffer, chunk]);
      this.wake();
    });
    socket.on("close", () => {
      this.closed = true;
      this.wake();
    });
  }

  wake() {
    const waiter = this.waiter;
    this.waiter = null;
    if (waiter) {
      waiter();
    }
  }

  async more() {
    if (this.closed) {
      throw new Error("the master closed the connection");
    }
    await new Promise((resolve) => {
      this.waiter = resolve;
    });
  }

  async readLine() {
    for (;;) {
      const read = readLine(this.buffer, 0);
      if (read !== null) {
        this.buffer = this.buffer.subarray(read.next);
        return read.line;
      }
      await this.more();
    }
  }

  async readExactly(n) {
    while (this.buffer.length < n) {
      await this.more();
    }
    const data = this.buffer.subarray(0, n);
    this.buffer = this.buffer.subarray(n);
    return data;
  }

  /** The snapshot a master sends after FULLRESYNC: like a bulk string, minus the trailing \r\n. */
  async readSnapshot() {
    const header = await this.readLine();
    if (!header.startsWith("$")) {
      throw new Error(`expected a snapshot but got '${header}'`);
    }
    return this.readExactly(Number.parseInt(header.substring(1), 10));
  }

  /** The next command and its size in bytes, or null once the master hangs up. */
  async readCommand() {
    for (;;) {
      const parsed = parseCommand(this.buffer, 0);
      if (parsed !== null) {
        this.buffer = this.buffer.subarray(parsed.end);
        return { args: parsed.args, size: parsed.end };
      }
      if (this.closed) {
        return null;
      }
      await this.more();
    }
  }
}

async function run(host, port, ourPort, commands) {
  const socket = net.connect({ host, port });
  socket.setNoDelay(true);
  socket.on("error", (e) => console.log(`Lost the connection to the master: ${e.message}`));
  const reader = new SocketReader(socket);
  const send = (...command) => socket.write(resp.bulkArray(command), "latin1");

  // Each step waits for the master's answer before moving on.
  send("PING");
  await reader.readLine();
  send("REPLCONF", "listening-port", String(ourPort));
  await reader.readLine();
  send("REPLCONF", "capa", "psync2");
  await reader.readLine();
  send("PSYNC", "?", "-1");
  await reader.readLine(); // +FULLRESYNC <id> <offset>
  commands.loadSnapshot(await reader.readSnapshot());

  // From here on the master streams its writes. We apply them without replying,
  // except to GETACK, which asks how many bytes we've processed so far.
  const master = new Client(socket, true);
  let processed = 0;
  for (;;) {
    const command = await reader.readCommand();
    if (command === null) {
      return;
    }
    if (isGetAck(command.args)) {
      // The answer leaves out this GETACK itself, which is still being processed.
      master.send(resp.bulkArray(["REPLCONF", "ACK", String(processed)]));
    } else if (command.args.length > 0) {
      commands.executeFromMaster(master, command.args);
    }
    processed += command.size;
  }
}

/** Connects to "host port" in the background. */
function follow(replicaOf, ourPort, commands) {
  const [host, port] = replicaOf.trim().split(/\s+/);
  run(host, Number.parseInt(port, 10), ourPort, commands).catch((e) => {
    console.log(`Lost the connection to the master: ${e.message}`);
  });
}

module.exports = { follow };
