import type { ByteReader } from "./byte_reader.ts";

const MAX_LINE = 8 * 1024;
const MAX_HEADERS = 100;
export const MAX_BODY = 16 * 1024 * 1024;

const INT32_MIN = -(2n ** 31n);
const INT32_MAX = 2n ** 31n - 1n;
const INT64_MIN = -(2n ** 63n);
const INT64_MAX = 2n ** 63n - 1n;

export class BadRequest extends Error {
  constructor(
    readonly status: number,
    message: string,
  ) {
    super(message);
  }
}

// Header names are stored lowercased.
export class Request {
  constructor(
    readonly method: string,
    readonly target: string,
    readonly version: string,
    readonly headers: ReadonlyMap<string, string>,
    readonly body: Buffer,
  ) {}

  header(name: string): string | undefined {
    return this.headers.get(name.toLowerCase());
  }

  path(): string {
    const question = this.target.indexOf("?");
    return question < 0 ? this.target : this.target.substring(0, question);
  }

  // 1.1 defaults to keep-alive, 1.0 defaults to close.
  keepAlive(): boolean {
    const tokens = (this.header("Connection") ?? "").toLowerCase();
    if (this.version === "HTTP/1.0") {
      return tokens.includes("keep-alive");
    }
    return !tokens.includes("close");
  }

  // null if the client closed cleanly between requests.
  static async read(reader: ByteReader): Promise<Request | null> {
    let requestLine = await readLine(reader);
    // RFC 9112 2.2: skip stray blank lines before the request line.
    while (requestLine === "") {
      requestLine = await readLine(reader);
    }
    if (requestLine === null) {
      return null;
    }

    const parts = splitOnSpaces(requestLine);
    const [method, target, version] = parts;
    if (parts.length !== 3 || !method || !target || version === undefined) {
      throw new BadRequest(400, `bad request line: ${requestLine}`);
    }
    if (version !== "HTTP/1.1" && version !== "HTTP/1.0") {
      throw new BadRequest(505, `unsupported version ${version}`);
    }

    const headers = new Map<string, string>();
    while (true) {
      const line = await readLine(reader);
      if (line === null) {
        throw new BadRequest(400, "connection closed in the middle of the headers");
      }
      if (line === "") {
        break;
      }
      if (headers.size >= MAX_HEADERS) {
        throw new BadRequest(431, "too many headers");
      }
      const colon = line.indexOf(":");
      if (colon <= 0) {
        throw new BadRequest(400, `bad header line: ${line}`);
      }
      const name = line.substring(0, colon).trim().toLowerCase();
      const value = line.substring(colon + 1).trim();
      // Repeated headers are equivalent to one comma-joined header.
      const first = headers.get(name);
      headers.set(name, first === undefined ? value : `${first}, ${value}`);
    }

    const body = await readBody(reader, headers);
    return new Request(method, target, version, headers, body);
  }
}

async function readBody(reader: ByteReader, headers: Map<string, string>): Promise<Buffer> {
  const transferEncoding = headers.get("transfer-encoding");
  if (transferEncoding !== undefined) {
    if (transferEncoding.toLowerCase() !== "chunked") {
      throw new BadRequest(501, `unsupported transfer encoding ${transferEncoding}`);
    }
    return readChunked(reader);
  }

  const contentLength = headers.get("content-length");
  if (contentLength === undefined) {
    return Buffer.alloc(0);
  }
  const length = parseInteger(contentLength, 10, INT64_MIN, INT64_MAX);
  if (length === null || length < 0n) {
    throw new BadRequest(400, `bad Content-Length: ${contentLength}`);
  }
  if (length > BigInt(MAX_BODY)) {
    throw new BadRequest(413, "body too big");
  }
  const body = await reader.readBytes(Number(length));
  if (BigInt(body.length) < length) {
    throw new BadRequest(400, "connection closed before the whole body arrived");
  }
  return body;
}

// "<hex size>\r\n<data>\r\n" repeated, terminated by a zero-size chunk.
async function readChunked(reader: ByteReader): Promise<Buffer> {
  const chunks: Buffer[] = [];
  let total = 0;
  while (true) {
    const sizeLine = await readLine(reader);
    if (sizeLine === null) {
      throw new BadRequest(400, "connection closed in the middle of a chunked body");
    }
    const semicolon = sizeLine.indexOf(";"); // ignore chunk extensions
    const hex = (semicolon < 0 ? sizeLine : sizeLine.substring(0, semicolon)).trim();
    const parsed = parseInteger(hex, 16, INT32_MIN, INT32_MAX);
    if (parsed === null) {
      throw new BadRequest(400, `bad chunk size: ${sizeLine}`);
    }
    const size = Number(parsed);
    if (size < 0 || total + size > MAX_BODY) {
      throw new BadRequest(413, "body too big");
    }
    if (size === 0) {
      // Skip any trailer headers.
      let trailer: string | null;
      do {
        trailer = await readLine(reader);
      } while (trailer !== null && trailer !== "");
      return Buffer.concat(chunks);
    }
    const chunk = await reader.readBytes(size);
    if (chunk.length < size) {
      throw new BadRequest(400, "connection closed in the middle of a chunk");
    }
    chunks.push(chunk);
    total += size;
    await readLine(reader); // trailing CRLF
  }
}

// Accepts bare LF as well as CRLF. null on clean EOF.
async function readLine(reader: ByteReader): Promise<string | null> {
  const { bytes, complete } = await reader.readLine(MAX_LINE);
  if (!complete) {
    if (bytes.length > MAX_LINE) {
      throw new BadRequest(431, "line too long");
    }
    if (bytes.length === 0) {
      return null;
    }
    throw new BadRequest(400, "connection closed in the middle of a line");
  }
  const length = bytes.length > 0 && bytes[bytes.length - 1] === 0x0d ? bytes.length - 1 : bytes.length;
  return bytes.toString("latin1", 0, length);
}

// Java-style split: trailing empties dropped, so "GET / HTTP/1.1 " is 3 parts
// but "GET  / HTTP/1.1" is 4.
function splitOnSpaces(line: string): string[] {
  const parts = line.split(" ");
  while (parts.length > 0 && parts[parts.length - 1] === "") {
    parts.pop();
  }
  return parts;
}

// Same acceptance rules as Long.parseLong / Integer.parseInt.
function parseInteger(text: string, radix: 10 | 16, min: bigint, max: bigint): bigint | null {
  const pattern = radix === 16 ? /^[+-]?[0-9a-fA-F]+$/ : /^[+-]?[0-9]+$/;
  if (!pattern.test(text)) {
    return null;
  }
  const negative = text.startsWith("-");
  const digits = text.replace(/^[+-]/, "");
  const magnitude = BigInt(radix === 16 ? `0x${digits}` : digits);
  const value = negative ? -magnitude : magnitude;
  return value < min || value > max ? null : value;
}
