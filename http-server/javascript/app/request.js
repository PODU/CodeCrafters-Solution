/** The request was malformed. status is the error to answer with, usually 400. */
export class BadRequest extends Error {
  constructor(status, message) {
    super(message);
    this.status = status;
  }
}

const MAX_LINE = 8 * 1024;
const MAX_HEADERS = 100;
export const MAX_BODY = 16 * 1024 * 1024;
const MAX_INT = 2n ** 31n - 1n;
const MAX_LONG = 2n ** 63n - 1n;

/**
 * Trims the same characters as Java's String.strip() does for Latin-1 text.
 * String.prototype.trim() would also eat the non-breaking space (0xA0).
 */
export function strip(text) {
  return text.replace(/^[\t\n\v\f\r\x1c-\x1f ]+|[\t\n\v\f\r\x1c-\x1f ]+$/g, "");
}

/** One parsed HTTP/1.x request. Header names are stored in lower case, since they're case-insensitive. */
export class Request {
  constructor(method, target, version, headers, body) {
    this.method = method;
    this.target = target;
    this.version = version;
    this.headers = headers;
    this.body = body;
  }

  header(name) {
    return this.headers.get(name.toLowerCase());
  }

  /** The path part of the target, without any "?query". */
  get path() {
    const question = this.target.indexOf("?");
    return question < 0 ? this.target : this.target.substring(0, question);
  }

  /**
   * Should the connection stay open after this request? HTTP/1.1 keeps it
   * open unless told "close", and HTTP/1.0 closes it unless told "keep-alive".
   */
  keepAlive() {
    const tokens = (this.header("Connection") ?? "").toLowerCase();
    if (this.version === "HTTP/1.0") {
      return tokens.includes("keep-alive");
    }
    return !tokens.includes("close");
  }

  /** Reads the next request, or returns null if the client closed the connection cleanly between requests. */
  static async read(reader) {
    let requestLine = await readLine(reader);
    // Some clients send stray blank lines between requests, and RFC 9112 says to skip them.
    while (requestLine === "") {
      requestLine = await readLine(reader);
    }
    if (requestLine === null) {
      return null;
    }

    const parts = requestLine.split(" ");
    while (parts.length > 0 && parts[parts.length - 1] === "") {
      parts.pop(); // like Java's split, ignore trailing empty parts
    }
    if (parts.length !== 3 || parts[0] === "" || parts[1] === "") {
      throw new BadRequest(400, `bad request line: ${requestLine}`);
    }
    const [method, target, version] = parts;
    if (version !== "HTTP/1.1" && version !== "HTTP/1.0") {
      throw new BadRequest(505, `unsupported version ${version}`);
    }

    const headers = new Map();
    while (true) {
      const line = await readLine(reader);
      if (line === null) {
        throw new BadRequest(400, "connection closed in the middle of the headers");
      }
      if (line === "") {
        break; // a blank line ends the headers
      }
      if (headers.size >= MAX_HEADERS) {
        throw new BadRequest(431, "too many headers");
      }
      const colon = line.indexOf(":");
      if (colon <= 0) {
        throw new BadRequest(400, `bad header line: ${line}`);
      }
      const name = strip(line.substring(0, colon)).toLowerCase();
      const value = strip(line.substring(colon + 1));
      // A repeated header is the same as one header with the values joined by commas.
      headers.set(name, headers.has(name) ? `${headers.get(name)}, ${value}` : value);
    }

    const body = await readBody(reader, headers);
    return new Request(method, target, version, headers, body);
  }
}

async function readBody(reader, headers) {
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
  // Accepts what Java's Long.parseLong does: an optional sign, then decimal digits.
  const length = /^[+-]?\d+$/.test(contentLength) ? BigInt(contentLength) : -1n;
  if (length < 0n || length > MAX_LONG) {
    throw new BadRequest(400, `bad Content-Length: ${contentLength}`);
  }
  if (length > BigInt(MAX_BODY)) {
    throw new BadRequest(413, "body too big");
  }
  const body = await reader.read(Number(length));
  if (body.length < length) {
    throw new BadRequest(400, "connection closed before the whole body arrived");
  }
  return body;
}

/** Chunked bodies are a series of "<size in hex>\r\n<data>\r\n", ending with a chunk of size 0. */
async function readChunked(reader) {
  const chunks = [];
  let total = 0;
  while (true) {
    const sizeLine = await readLine(reader);
    if (sizeLine === null) {
      throw new BadRequest(400, "connection closed in the middle of a chunked body");
    }
    const semicolon = sizeLine.indexOf(";"); // chunk extensions can follow the size; they're ignored
    const size = parseChunkSize(strip(semicolon < 0 ? sizeLine : sizeLine.substring(0, semicolon)));
    if (size === null) {
      throw new BadRequest(400, `bad chunk size: ${sizeLine}`);
    }
    if (size < 0 || total + size > MAX_BODY) {
      throw new BadRequest(413, "body too big");
    }
    if (size === 0) {
      // Optional trailer headers follow the last chunk, up to a blank line.
      let trailer;
      do {
        trailer = await readLine(reader);
      } while (trailer !== null && trailer !== "");
      return Buffer.concat(chunks, total);
    }
    const chunk = await reader.read(size);
    if (chunk.length < size) {
      throw new BadRequest(400, "connection closed in the middle of a chunk");
    }
    chunks.push(chunk);
    total += size;
    await readLine(reader); // the CRLF after each chunk's data
  }
}

/** Parses hex the way Java's Integer.parseInt(hex, 16) does, or returns null where it would throw. */
function parseChunkSize(hex) {
  const match = /^([+-]?)([0-9a-fA-F]+)$/.exec(hex);
  if (match === null) {
    return null;
  }
  const magnitude = BigInt(`0x${match[2]}`);
  const size = match[1] === "-" ? -magnitude : magnitude;
  return size < -MAX_INT - 1n || size > MAX_INT ? null : Number(size);
}

/**
 * Reads one line, without its line ending. Lines should end in CRLF, but a bare
 * LF is accepted too. Returns null at the end of the stream if nothing was read.
 */
async function readLine(reader) {
  const parts = [];
  let length = 0;
  while (true) {
    const available = await reader.peek();
    if (available === null) {
      if (length === 0) {
        return null;
      }
      throw new BadRequest(400, "connection closed in the middle of a line");
    }
    const newline = available.indexOf(0x0a);
    const end = newline < 0 ? available.length : newline;
    if (length + end > MAX_LINE) {
      throw new BadRequest(431, "line too long");
    }
    parts.push(available.subarray(0, end));
    length += end;
    if (newline >= 0) {
      reader.consume(end + 1);
      break;
    }
    reader.consume(end);
  }
  const bytes = Buffer.concat(parts, length);
  const end = length > 0 && bytes[length - 1] === 0x0d ? length - 1 : length;
  return bytes.toString("latin1", 0, end);
}
