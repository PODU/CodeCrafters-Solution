import * as fs from "node:fs";
import * as path from "node:path";
import { sha1, type Repository } from "./repository.ts";

/** One checked-out file. The path uses "/" separators and is relative to the work tree. */
export interface IndexEntry {
  path: Buffer;
  mode: string;
  hash: string;
  size: number;
}

/**
 * Writes .git/index, the staging area, after a checkout. Without it, real git
 * thinks every file was deleted. Format: https://git-scm.com/docs/index-format (version 2).
 */
export function writeIndex(repository: Repository, entries: IndexEntry[]): void {
  const sorted = [...entries].sort((a, b) => Buffer.compare(a.path, b.path));
  const header = Buffer.alloc(12);
  header.write("DIRC", 0, "ascii");
  header.writeUInt32BE(2, 4);
  header.writeUInt32BE(sorted.length, 8);

  const parts: Buffer[] = [header];
  for (const entry of sorted) {
    // ctime, mtime, device, inode are left at zero. Git sees the stat data
    // doesn't match, checks the contents instead, and fills it in.
    const fixed = Buffer.alloc(62);
    fixed.writeUInt32BE(parseInt(entry.mode, 8), 24);
    // uid and gid (28, 32) stay zero.
    fixed.writeUInt32BE(entry.size >>> 0, 36);
    Buffer.from(entry.hash, "hex").copy(fixed, 40);
    fixed.writeUInt16BE(Math.min(entry.path.length, 0xfff), 60);
    // Each entry is NUL-padded to a multiple of 8 bytes, with at least one NUL.
    const padding = Buffer.alloc(8 - ((62 + entry.path.length) % 8));
    parts.push(fixed, entry.path, padding);
  }
  const body = Buffer.concat(parts);
  fs.writeFileSync(path.join(repository.gitDir, "index"), Buffer.concat([body, sha1(body)]));
}
