const crypto = require("crypto");
const fs = require("fs");
const path = require("path");
const zlib = require("zlib");

/** A failure that ends the program the way git does: "fatal: ..." and exit 128. */
class GitError extends Error {}

function withHeader(type, content) {
  return Buffer.concat([Buffer.from(`${type} ${content.length}\0`), content]);
}

function sha1(data) {
  return crypto.createHash("sha1").update(data).digest();
}

/** The hash an object would get, without storing it. */
function hashObject(type, content) {
  return sha1(withHeader(type, content)).toString("hex");
}

/**
 * The .git directory, and the object database inside it. Every object is stored
 * as its own zlib-compressed file, named after the SHA-1 of "<type> <size>\0<content>".
 */
class Repository {
  constructor(workTree) {
    this.workTree = workTree;
    this.gitDir = path.join(workTree, ".git");
  }

  init(branch = "main") {
    for (const dir of ["objects", "refs/heads", "refs/tags"]) {
      fs.mkdirSync(path.join(this.gitDir, dir), { recursive: true });
    }
    fs.writeFileSync(path.join(this.gitDir, "HEAD"), `ref: refs/heads/${branch}\n`);
  }

  /** Stores an object, if it isn't already there, and returns its hash in hex. */
  write(type, content) {
    const stored = withHeader(type, content);
    const hash = sha1(stored).toString("hex");
    const file = this.objectPath(hash);
    if (!fs.existsSync(file)) {
      fs.mkdirSync(path.dirname(file), { recursive: true });
      // Write somewhere else first and move it into place, so a crash can't leave half an object behind.
      const tmp = path.join(path.dirname(file), `tmp_obj_${process.pid}_${crypto.randomBytes(4).toString("hex")}`);
      fs.writeFileSync(tmp, zlib.deflateSync(stored));
      fs.renameSync(tmp, file);
    }
    return hash;
  }

  /** @returns {{type: string, content: Buffer}} */
  read(hash) {
    const file = this.objectPath(hash);
    if (hash.length < 3 || !fs.existsSync(file)) {
      throw new GitError(`Not a valid object name ${hash}`);
    }
    let stored;
    try {
      stored = zlib.inflateSync(fs.readFileSync(file));
    } catch (e) {
      throw new GitError(`object ${hash} is corrupt`);
    }
    const space = stored.indexOf(0x20);
    const nul = stored.indexOf(0x00, space);
    return { type: stored.subarray(0, space).toString("ascii"), content: stored.subarray(nul + 1) };
  }

  writeRef(name, hash) {
    const ref = path.join(this.gitDir, name);
    fs.mkdirSync(path.dirname(ref), { recursive: true });
    fs.writeFileSync(ref, `${hash}\n`);
  }

  objectPath(hash) {
    // The first two hex digits become a directory, so no one directory ends up with millions of files.
    return path.join(this.gitDir, "objects", hash.slice(0, 2), hash.slice(2));
  }
}

module.exports = { GitError, Repository, hashObject, sha1 };
