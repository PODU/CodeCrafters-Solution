import * as fs from "node:fs";
import * as path from "node:path";
import type { Config } from "./config.ts";
import { RespParser } from "./parser.ts";
import { bulkArray } from "./resp.ts";

/**
 * The append-only file: every write, in the same format clients send it, so it
 * can be replayed after a restart. A manifest next to it says which file is the
 * one currently being written to.
 */
export class Aof {
  private readonly fd: number;
  private readonly syncEveryWrite: boolean;

  private constructor(fd: number, syncEveryWrite: boolean) {
    this.fd = fd;
    this.syncEveryWrite = syncEveryWrite;
  }

  /** Sets up the directory, manifest and file if they're missing, and replays whatever is already there. */
  static open(config: Config, replay: (command: Buffer[]) => void): Aof {
    const directory = path.join(config.require("dir"), config.require("appenddirname"));
    const baseName = config.require("appendfilename");
    const manifest = path.join(directory, `${baseName}.manifest`);

    let fileName: string;
    if (fs.existsSync(manifest)) {
      fileName = incrementalFileIn(manifest, baseName);
    } else {
      fs.mkdirSync(directory, { recursive: true });
      fileName = `${baseName}.1.incr.aof`;
      fs.writeFileSync(path.join(directory, fileName), Buffer.alloc(0));
      fs.writeFileSync(manifest, `file ${fileName} seq 1 type i\n`);
    }

    const file = path.join(directory, fileName);
    if (fs.existsSync(file)) {
      replayFrom(file, replay);
    }
    const fd = fs.openSync(file, "a");
    return new Aof(fd, (config.get("appendfsync") ?? "").toLowerCase() === "always");
  }

  append(command: readonly Buffer[]): void {
    fs.writeSync(this.fd, bulkArray(command));
    if (this.syncEveryWrite) {
      // "always" means it must be on disk before the client hears back.
      fs.fsyncSync(this.fd);
    }
  }
}

/** Manifest lines look like: file appendonly.aof.1.incr.aof seq 1 type i */
function incrementalFileIn(manifest: string, baseName: string): string {
  let found: string | null = null;
  for (const line of fs.readFileSync(manifest, "latin1").split(/\r?\n/)) {
    const words = line.trim().split(/\s+/);
    let name: string | null = null;
    let type: string | null = null;
    for (let i = 0; i + 1 < words.length; i += 2) {
      if (words[i] === "file") {
        name = words[i + 1]!;
      } else if (words[i] === "type") {
        type = words[i + 1]!;
      }
    }
    if (type === "i" && name !== null) {
      found = name; // if there are several, the last one is the newest
    }
  }
  return found ?? `${baseName}.1.incr.aof`;
}

/** A crash can leave half a command at the end. Everything before it still counts. */
function replayFrom(file: string, replay: (command: Buffer[]) => void): void {
  const parser = new RespParser();
  parser.feed(fs.readFileSync(file));
  for (let parsed = parser.nextCommand(); parsed !== undefined; parsed = parser.nextCommand()) {
    if (parsed.value.length > 0) {
      replay(parsed.value);
    }
  }
}
