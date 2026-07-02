import { mkdir, readFile, stat, writeFile } from "node:fs/promises";
import path from "node:path";
import type { Request } from "./request.ts";
import { Response } from "./response.ts";

/**
 *   GET  /
 *   GET  /echo/{text}
 *   GET  /user-agent
 *   GET  /files/{name}
 *   POST /files/{name}
 * HEAD is accepted wherever GET is.
 */
export class Routes {
  private readonly directory: string | null;

  constructor(directory: string | null) {
    this.directory = directory === null ? null : path.resolve(directory);
  }

  async handle(request: Request): Promise<Response> {
    const p = request.path();
    const method = request.method === "HEAD" ? "GET" : request.method;

    if (p === "/") {
      return method === "GET" ? new Response(200) : notAllowed("GET, HEAD");
    }
    if (p.startsWith("/echo/")) {
      return method === "GET" ? Response.text(p.substring("/echo/".length)) : notAllowed("GET, HEAD");
    }
    if (p === "/user-agent") {
      if (method !== "GET") {
        return notAllowed("GET, HEAD");
      }
      return Response.text(request.header("User-Agent") ?? "");
    }
    if (p.startsWith("/files/") && this.directory !== null) {
      const name = p.substring("/files/".length);
      switch (method) {
        case "GET":
          return this.readFile(this.directory, name);
        case "POST":
          return this.writeFile(this.directory, name, request.body);
        default:
          return notAllowed("GET, HEAD, POST");
      }
    }
    return new Response(404);
  }

  private async readFile(directory: string, name: string): Promise<Response> {
    const file = resolve(directory, name);
    if (file === null || !(await isRegularFile(file))) {
      return new Response(404);
    }
    try {
      return new Response(200).withBody("application/octet-stream", await readFile(file));
    } catch (error) {
      if (errorCode(error) === "ENOENT") {
        return new Response(404); // raced with a delete
      }
      throw error;
    }
  }

  private async writeFile(directory: string, name: string, content: Buffer): Promise<Response> {
    const file = resolve(directory, name);
    if (file === null || (await isDirectory(file))) {
      return new Response(403);
    }
    await mkdir(path.dirname(file), { recursive: true });
    await writeFile(file, content);
    return new Response(201);
  }
}

// e.g. "deflate, gzip;q=0.8". q=0 means explicitly refused.
export function acceptsGzip(request: Request): boolean {
  const accepted = request.header("Accept-Encoding");
  if (accepted === undefined) {
    return false;
  }
  for (const entry of accepted.split(",")) {
    const [coding = "", ...params] = entry.split(";");
    if (coding.trim().toLowerCase() !== "gzip") {
      continue;
    }
    for (const raw of params) {
      const param = raw.trim().toLowerCase();
      if (param.startsWith("q=")) {
        const q = param.substring(2);
        return /^[+-]?(\d+\.?\d*|\.\d+)(e[+-]?\d+)?$/.test(q) && Number(q) > 0;
      }
    }
    return true;
  }
  return false;
}

// null for anything that escapes the directory ("../../etc/passwd").
function resolve(directory: string, name: string): string | null {
  const decoded = percentDecode(name);
  if (decoded === null || decoded === "" || decoded.includes("\0")) {
    return null;
  }
  const file = path.resolve(directory, decoded);
  const relative = path.relative(directory, file);
  const inside = relative !== "" && !path.isAbsolute(relative) && relative.split(path.sep)[0] !== "..";
  return inside ? file : null;
}

// null on a broken escape. Unescaped text still goes through the UTF-8 decode,
// otherwise a raw "é" (read as Latin-1) would come out as "Ã©".
function percentDecode(text: string): string | null {
  const out = Buffer.alloc(text.length);
  let length = 0;
  for (let i = 0; i < text.length; i++) {
    const c = text.charCodeAt(i);
    if (c === 0x25 /* % */) {
      if (i + 2 >= text.length) {
        return null;
      }
      const high = hexDigit(text[i + 1]!);
      const low = hexDigit(text[i + 2]!);
      if (high < 0 || low < 0) {
        return null;
      }
      out[length++] = (high << 4) | low;
      i += 2;
    } else {
      out[length++] = c & 0xff;
    }
  }
  return out.toString("utf8", 0, length);
}

function hexDigit(c: string): number {
  return /^[0-9a-fA-F]$/.test(c) ? parseInt(c, 16) : -1;
}

function notAllowed(allowed: string): Response {
  return new Response(405).header("Allow", allowed);
}

async function isRegularFile(file: string): Promise<boolean> {
  try {
    return (await stat(file)).isFile();
  } catch {
    return false;
  }
}

async function isDirectory(file: string): Promise<boolean> {
  try {
    return (await stat(file)).isDirectory();
  } catch {
    return false;
  }
}

function errorCode(error: unknown): string | undefined {
  return error instanceof Error && "code" in error && typeof error.code === "string" ? error.code : undefined;
}
