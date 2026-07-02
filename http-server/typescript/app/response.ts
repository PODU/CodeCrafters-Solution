import type { Writable } from "node:stream";
import { gzipSync } from "node:zlib";

const REASONS: ReadonlyMap<number, string> = new Map([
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

export class Response {
  private readonly headers = new Map<string, string>();
  private body: Buffer = Buffer.alloc(0);

  constructor(readonly status: number) {}

  // Requests are decoded as Latin-1, so encoding back the same way echoes the exact bytes.
  static text(text: string): Response {
    return new Response(200).withBody("text/plain", Buffer.from(text, "latin1"));
  }

  header(name: string, value: string): this {
    this.headers.set(name, value);
    return this;
  }

  withBody(contentType: string, content: Buffer): this {
    this.headers.set("Content-Type", contentType);
    this.body = content;
    return this;
  }

  gzip(): this {
    this.body = gzipSync(this.body);
    this.headers.set("Content-Encoding", "gzip");
    return this;
  }

  hasBody(): boolean {
    return this.body.length > 0;
  }

  // includeBody is false for HEAD: same headers, no body.
  writeTo(out: Writable, includeBody: boolean): void {
    let head = `HTTP/1.1 ${this.status} ${REASONS.get(this.status) ?? "Unknown"}\r\n`;
    for (const [name, value] of this.headers) {
      head += `${name}: ${value}\r\n`;
    }
    // Always send Content-Length (even 0) so keep-alive clients can frame responses.
    head += `Content-Length: ${this.body.length}\r\n`;
    head += "\r\n";
    const headBytes = Buffer.from(head, "latin1");
    out.write(includeBody ? Buffer.concat([headBytes, this.body]) : headBytes);
  }
}
