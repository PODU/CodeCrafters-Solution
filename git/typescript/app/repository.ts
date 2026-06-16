import { createHash, randomBytes } from "node:crypto";
import * as fs from "node:fs";
import * as path from "node:path";
import * as zlib from "node:zlib";

/** A failure that ends the program the way git does: "fatal: ..." and exit 128. */
export class GitError extends Error {}

export type ObjectType = "blob" | "tree" | "commit" | "tag";

export interface GitObject {
  type: ObjectType;
  content: Buffer;
}

function withHeader(type: ObjectType, content: Buffer): Buffer {
  return Buffer.concat([Buffer.from(`${type} ${content.length}\0`), content]);
}

export function sha1(data: Buffer): Buffer {
  return createHash("sha1").update(data).digest();
}

/** The hash an object would get, without storing it. */
export function hashObject(type: ObjectType, content: Buffer): string {
  return sha1(withHeader(type, content)).toString("hex");
}

/**
 * The .git directory, and the object database inside it. Every object is stored
 * as its own zlib-compressed file, named after the SHA-1 of "<type> <size>\0<content>".
 */
export class Repository {
  readonly workTree: string;
  readonly gitDir: string;

  constructor(workTree: string) {
    this.workTree = workTree;
    this.gitDir = path.join(workTree, ".git");
  }

  init(branch = "main"): void {
    for (const dir of ["objects", "refs/heads", "refs/tags"]) {
      fs.mkdirSync(path.join(this.gitDir, dir), { recursive: true });
    }
    fs.writeFileSync(path.join(this.gitDir, "HEAD"), `ref: refs/heads/${branch}\n`);
  }

  write(type: ObjectType, content: Buffer): string {
    const stored = withHeader(type, content);
    const hash = sha1(stored).toString("hex");
    const file = this.objectPath(hash);
    if (!fs.existsSync(file)) {
      fs.mkdirSync(path.dirname(file), { recursive: true });
      // Write somewhere else first and move it into place, so a crash can't leave half an object behind.
      const temporary = path.join(path.dirname(file), `tmp_obj_${process.pid}_${randomBytes(4).toString("hex")}`);
      fs.writeFileSync(temporary, zlib.deflateSync(stored));
      fs.renameSync(temporary, file);
    }
    return hash;
  }

  read(hash: string): GitObject {
    const file = this.objectPath(hash);
    if (hash.length < 3 || !fs.existsSync(file)) {
      throw new GitError(`Not a valid object name ${hash}`);
    }
    let stored: Buffer;
    try {
      stored = zlib.inflateSync(fs.readFileSync(file));
    } catch {
      throw new GitError(`object ${hash} is corrupt`);
    }
    const space = stored.indexOf(0x20);
    const nul = stored.indexOf(0x00, space);
    return { type: stored.subarray(0, space).toString("ascii") as ObjectType, content: stored.subarray(nul + 1) };
  }

  writeRef(name: string, hash: string): void {
    const ref = path.join(this.gitDir, name);
    fs.mkdirSync(path.dirname(ref), { recursive: true });
    fs.writeFileSync(ref, `${hash}\n`);
  }

  private objectPath(hash: string): string {
    // The first two hex digits become a directory, so no one directory ends up with millions of files.
    return path.join(this.gitDir, "objects", hash.slice(0, 2), hash.slice(2));
  }
}
