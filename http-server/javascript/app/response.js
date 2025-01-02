import { gzipSync } from "node:zlib";

const REASONS = new Map([
  [200, "OK"],
  [201, "Created"],
  [400, "Bad Request"],
  [403, "Forbidden"],
  [404, "Not Found"],
  [405, "Method Not Allowed"],
  [413, "Content Too Large"],
  [431, "Request Header Fields Too Large"],
  [500, "Internal Server Error"],
  [501, "Not Implemented"],
  [505, "HTTP Version Not Supported"],
]);

/** An HTTP response, built up and then written out in one go. */
export class Response {
  #headers = new Map();
  #body = Buffer.alloc(0);

  constructor(status) {
    this.status = status;
  }

  /**
   * text comes from the request, which is read as Latin-1 (one char per byte), so
   * encoding it the same way sends back exactly the bytes the client sent.
   */
  static text(text) {
    return new Response(200).body("text/plain", Buffer.from(text, "latin1"));
  }

  header(name, value) {
    this.#headers.set(name, value);
    return this;
  }

  body(contentType, content) {
    this.#headers.set("Content-Type", contentType);
    this.#body = content;
    return this;
  }

  /** Compresses the body with gzip. Content-Length, added when writing, then gives the compressed size. */
  gzip() {
    this.#body = gzipSync(this.#body);
    this.#headers.set("Content-Encoding", "gzip");
    return this;
  }

  hasBody() {
    return this.#body.length > 0;
  }

  /**
   * A response to HEAD gets the same headers as GET would, but no body.
   * Resolves once the socket has taken the bytes, and rejects if it can't.
   */
  writeTo(socket, includeBody) {
    let head = `HTTP/1.1 ${this.status} ${REASONS.get(this.status) ?? "Unknown"}\r\n`;
    for (const [name, value] of this.#headers) {
      head += `${name}: ${value}\r\n`;
    }
    // Content-Length is always sent, even when it's 0. Without it, a client on a
    // kept-alive connection can't tell where this response ends and the next begins.
    head += `Content-Length: ${this.#body.length}\r\n\r\n`;
    const bytes = Buffer.from(head, "latin1");
    const data = includeBody ? Buffer.concat([bytes, this.#body]) : bytes;
    return new Promise((resolve, reject) => {
      socket.write(data, (error) => (error ? reject(error) : resolve()));
    });
  }
}
