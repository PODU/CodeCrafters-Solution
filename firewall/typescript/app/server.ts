import { createServer, type Socket } from "node:net";
import type { HeaderList } from "./inspection.ts";

// A small HTTP/1.1 server over raw sockets, the counterpart of httpclient.ts.
// It reads one request per connection and writes each response byte for byte.
// Bun's node:http (and Bun.serve) add "Content-Length: 0" to 204 responses,
// which HTTP forbids, so the firewall can't use them.

const MAX_HEAD_BYTES = 64 * 1024;
const REQUEST_LINE = /^([!#$%&'*+.^_`|~0-9A-Za-z-]+) (\S+) HTTP\/(\d\.\d)$/;

export class Request {
  readonly method: string;
  readonly target: Buffer; // raw bytes, exactly as sent
  readonly version: string;
  readonly headers: HeaderList;
  private readonly socket: Socket;
  private readonly buffered: Buffer; // body bytes that arrived with the head

  constructor(method: string, target: Buffer, version: string, headers: HeaderList, socket: Socket, buffered: Buffer) {
    this.method = method;
    this.target = target;
    this.version = version;
    this.headers = headers;
    this.socket = socket;
    this.buffered = buffered;
  }

  /** Read exactly `length` body bytes. Rejects if the client hangs up first. */
  readBody(length: number): Promise<Buffer> {
    return new Promise((resolve, reject) => {
      const chunks = [this.buffered];
      let total = this.buffered.length;
      const cleanup = () => {
        this.socket.off("data", onData).off("end", onClose).off("close", onClose).off("error", onClose);
        this.socket.pause();
      };
      const complete = () => {
        if (total < length) return false;
        cleanup();
        resolve(Buffer.concat(chunks).subarray(0, length));
        return true;
      };
      const onData = (chunk: Buffer) => {
        chunks.push(chunk);
        total += chunk.length;
        complete();
      };
      const onClose = () => {
        cleanup();
        reject(new Error("connection closed early"));
      };
      if (complete()) return;
      this.socket.on("data", onData).on("end", onClose).on("close", onClose).on("error", onClose);
      this.socket.resume();
    });
  }
}

export class Reply {
  sent = false;
  private readonly socket: Socket;

  constructor(socket: Socket) {
    this.socket = socket;
  }

  send(status: number, reason: string, headers: HeaderList, body: Buffer): void {
    if (this.sent) return;
    this.sent = true;
    const head = `HTTP/1.1 ${status} ${reason}\r\n${headers.map(([n, v]) => `${n}: ${v}\r\n`).join("")}\r\n`;
    this.socket.end(Buffer.concat([Buffer.from(head, "latin1"), body]));
  }

  destroy(): void {
    this.socket.destroy();
  }
}

function parseHead(head: Buffer, rest: Buffer, socket: Socket): Request | undefined {
  // A server should ignore empty lines before the request line.
  const lines = head.toString("latin1").replace(/^(\r\n)+/, "").split("\r\n");
  const match = REQUEST_LINE.exec(lines[0] ?? "");
  if (!match) return undefined;
  const headers: HeaderList = [];
  for (const line of lines.slice(1)) {
    const colon = line.indexOf(":");
    if (colon <= 0 || /\s/.test(line.slice(0, colon))) return undefined;
    headers.push([line.slice(0, colon), line.slice(colon + 1).trim()]);
  }
  return new Request(match[1]!, Buffer.from(match[2]!, "latin1"), match[3]!, headers, socket, rest);
}

function badRequest(socket: Socket): void {
  socket.end("HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
}

export function serve(port: number, host: string, handler: (request: Request, reply: Reply) => void, onListening: () => void): void {
  // Half-open, so a client that shuts down its side after sending still gets an answer.
  const server = createServer({ allowHalfOpen: true }, (socket) => {
    socket.on("error", () => socket.destroy());
    let buffer = Buffer.alloc(0);
    const onEnd = () => socket.destroy(); // hung up before finishing the head
    const onData = (chunk: Buffer) => {
      buffer = Buffer.concat([buffer, chunk]);
      const end = buffer.indexOf("\r\n\r\n");
      if (end < 0) {
        if (buffer.length > MAX_HEAD_BYTES) badRequest(socket);
        return;
      }
      socket.off("data", onData).off("end", onEnd);
      socket.pause();
      const request = parseHead(buffer.subarray(0, end), buffer.subarray(end + 4), socket);
      if (request) handler(request, new Reply(socket));
      else badRequest(socket);
    };
    socket.on("data", onData).on("end", onEnd);
  });
  server.listen(port, host, onListening);
}
