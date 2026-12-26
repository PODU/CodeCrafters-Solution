import { connect } from "node:net";

// A small HTTP/1.1 client over a raw socket. It enforces one absolute
// deadline for the whole exchange (a trickling peer cannot extend it), and
// keeps exact control of the header bytes sent and received.

export class Truncated extends Error {}
export class TooLarge extends Error {}

export interface Response {
  status: number;
  reason: string;
  headers: [string, string][]; // in order, latin-1 values
  body: Buffer;
}

export function headerOf(response: Response, name: string): string | undefined {
  const lower = name.toLowerCase();
  return response.headers.find(([key]) => key.toLowerCase() === lower)?.[1];
}

interface Options {
  host: string;
  port: number;
  request: Buffer;
  timeoutMs: number;
  maxBody?: number; // accept at most this many body bytes
}

type Parsed = { done: true; response: Response } | { done: false };

export function exchange(options: Options): Promise<Response> {
  return new Promise((resolve, reject) => {
    let buffer = Buffer.alloc(0);
    let settled = false;
    const socket = connect({ host: options.host, port: options.port });
    const finish = (error: Error | null, response?: Response) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      socket.destroy();
      if (error) reject(error);
      else resolve(response!);
    };
    const timer = setTimeout(() => finish(new Truncated("deadline exceeded")), options.timeoutMs);
    const attempt = (eof: boolean) => {
      try {
        const parsed = parse(buffer, eof, options.maxBody);
        if (parsed.done) finish(null, parsed.response);
        else if (eof) finish(new Truncated("connection closed early"));
      } catch (error) {
        finish(error as Error);
      }
    };
    socket.on("connect", () => socket.write(options.request));
    socket.on("data", (chunk: Buffer) => {
      buffer = Buffer.concat([buffer, chunk]);
      attempt(false);
    });
    socket.on("end", () => attempt(true));
    socket.on("error", (error) => finish(new Truncated(error.message)));
    socket.on("close", () => attempt(true));
  });
}

function parse(buffer: Buffer, eof: boolean, maxBody: number | undefined): Parsed {
  let offset = 0;
  let status = 0;
  let reason = "";
  let lines: string[] = [];
  for (;;) {
    const end = buffer.indexOf("\r\n\r\n", offset);
    if (end < 0) return { done: false };
    lines = buffer.subarray(offset, end).toString("latin1").split("\r\n");
    offset = end + 4;
    const match = /^HTTP\/\d\.\d (\d{3})(?: (.*))?$/.exec(lines[0]);
    if (!match) throw new Truncated("malformed status line");
    status = Number(match[1]);
    reason = match[2] ?? "";
    if (status >= 100 && status < 200 && status !== 101) continue; // interim
    break;
  }
  const headers: [string, string][] = [];
  for (const line of lines.slice(1)) {
    const colon = line.indexOf(":");
    if (colon > 0) headers.push([line.slice(0, colon).trim(), line.slice(colon + 1).trim()]);
  }
  const response: Response = { status, reason, headers, body: Buffer.alloc(0) };
  if (status === 204 || status === 304 || (status >= 100 && status < 200)) {
    return { done: true, response };
  }
  const rest = buffer.subarray(offset);
  const encoding = (headerOf(response, "Transfer-Encoding") ?? "").toLowerCase();
  const declared = headerOf(response, "Content-Length");
  if (encoding.includes("chunked")) {
    const body = parseChunked(rest, maxBody);
    if (body === null) return { done: false };
    response.body = body;
    return { done: true, response };
  }
  if (maxBody !== undefined && rest.length > maxBody) throw new TooLarge();
  if (declared !== undefined) {
    if (!/^\d+$/.test(declared)) throw new Truncated("invalid Content-Length");
    const size = Number(declared);
    if (rest.length < size) return { done: false };
    response.body = rest.subarray(0, size);
    return { done: true, response };
  }
  if (!eof) return { done: false };
  response.body = rest;
  return { done: true, response };
}

function parseChunked(data: Buffer, maxBody: number | undefined): Buffer | null {
  const parts: Buffer[] = [];
  let total = 0;
  let offset = 0;
  for (;;) {
    const lineEnd = data.indexOf("\r\n", offset);
    if (lineEnd < 0) return null;
    const size = parseInt(data.subarray(offset, lineEnd).toString("latin1").split(";")[0].trim(), 16);
    if (Number.isNaN(size)) throw new Truncated("invalid chunk size");
    offset = lineEnd + 2;
    if (size === 0) return data.indexOf("\r\n", offset) < 0 ? null : Buffer.concat(parts);
    if (data.length < offset + size + 2) {
      if (maxBody !== undefined && total + data.length - offset > maxBody) throw new TooLarge();
      return null;
    }
    parts.push(data.subarray(offset, offset + size));
    total += size;
    if (maxBody !== undefined && total > maxBody) throw new TooLarge();
    offset += size + 2;
  }
}
