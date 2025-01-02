import { mkdir, readFile, stat, writeFile } from "node:fs/promises";
import path from "node:path";
import { strip } from "./request.js";
import { Response } from "./response.js";

/**
 * The endpoints:
 *   GET  /                  200, empty
 *   GET  /echo/{text}       the text back, as text/plain
 *   GET  /user-agent        the User-Agent header back
 *   GET  /files/{name}      a file from the --directory
 *   POST /files/{name}      saves the body as a file in the --directory
 * HEAD works wherever GET does.
 */
export class Routes {
  #directory; // null when --directory wasn't given

  constructor(directory) {
    this.#directory = directory === null ? null : path.resolve(directory);
  }

  async handle(request) {
    const requestPath = request.path;
    const method = request.method === "HEAD" ? "GET" : request.method;

    if (requestPath === "/") {
      return method === "GET" ? new Response(200) : notAllowed("GET, HEAD");
    }
    if (requestPath.startsWith("/echo/")) {
      return method === "GET" ? Response.text(requestPath.substring("/echo/".length)) : notAllowed("GET, HEAD");
    }
    if (requestPath === "/user-agent") {
      return method === "GET" ? Response.text(request.header("User-Agent") ?? "") : notAllowed("GET, HEAD");
    }
    if (requestPath.startsWith("/files/") && this.#directory !== null) {
      const name = requestPath.substring("/files/".length);
      switch (method) {
        case "GET":
          return this.#readFile(name);
        case "POST":
          return this.#writeFile(name, request.body);
        default:
          return notAllowed("GET, HEAD, POST");
      }
    }
    return new Response(404);
  }

  async #readFile(name) {
    const file = this.#resolve(name);
    if (file === null || !(await isRegularFile(file))) {
      return new Response(404);
    }
    try {
      return new Response(200).body("application/octet-stream", await readFile(file));
    } catch (error) {
      if (error.code === "ENOENT") {
        return new Response(404); // deleted just now
      }
      throw error;
    }
  }

  async #writeFile(name, content) {
    const file = this.#resolve(name);
    if (file === null || (await isDirectory(file))) {
      return new Response(403);
    }
    await mkdir(path.dirname(file), { recursive: true });
    await writeFile(file, content);
    return new Response(201);
  }

  /**
   * Maps a name from the URL to a file in the directory. Returns null for
   * names that would escape it, like "../../etc/passwd".
   */
  #resolve(name) {
    const decoded = percentDecode(name);
    if (decoded === null || decoded === "" || decoded.includes("\0")) {
      return null;
    }
    const file = path.resolve(this.#directory, decoded);
    const inside = this.#directory.endsWith(path.sep) ? this.#directory : this.#directory + path.sep;
    return file.startsWith(inside) ? file : null;
  }
}

async function isRegularFile(file) {
  try {
    return (await stat(file)).isFile();
  } catch {
    return false;
  }
}

async function isDirectory(file) {
  try {
    return (await stat(file)).isDirectory();
  } catch {
    return false;
  }
}

/**
 * Turns %2F and friends back into characters. Returns null if an escape is broken.
 * Names without escapes go through the UTF-8 decode too, or a raw "é" would become "Ã©".
 */
function percentDecode(text) {
  const out = Buffer.alloc(text.length);
  let length = 0;
  for (let i = 0; i < text.length; i++) {
    const c = text.charCodeAt(i);
    if (c === 0x25) {
      const escape = text.substring(i + 1, i + 3);
      if (!/^[0-9a-fA-F]{2}$/.test(escape)) {
        return null;
      }
      out[length++] = parseInt(escape, 16);
      i += 2;
    } else {
      out[length++] = c; // the target was read as Latin-1, so each character is one byte
    }
  }
  return out.toString("utf8", 0, length);
}

function notAllowed(allowed) {
  return new Response(405).header("Allow", allowed);
}

/**
 * Picks gzip if the client's Accept-Encoding lists it, like "deflate, gzip;q=0.8".
 * A q of 0 means "not this one".
 */
export function acceptsGzip(request) {
  const accepted = request.header("Accept-Encoding");
  if (accepted === undefined) {
    return false;
  }
  for (const entry of accepted.split(",")) {
    const parts = entry.split(";");
    if (strip(parts[0]).toLowerCase() !== "gzip") {
      continue;
    }
    for (const part of parts.slice(1)) {
      const parameter = strip(part).toLowerCase();
      if (parameter.startsWith("q=")) {
        return parseQuality(parameter.substring(2)) > 0;
      }
    }
    return true;
  }
  return false;
}

/** Reads a q-value like Java's Double.parseDouble would (decimal forms), or NaN if it can't. */
function parseQuality(text) {
  const match = /^([+-]?(?:\d+\.?\d*|\.\d+)(?:e[+-]?\d+)?)[fd]?$/.exec(text);
  return match === null ? NaN : Number(match[1]);
}
