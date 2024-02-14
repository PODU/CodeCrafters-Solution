"use strict";
// The append-only file: every write, in the same format clients send it, so it
// can be replayed after a restart. A manifest next to it says which file is the
// one currently being written to.

const fs = require("fs");
const path = require("path");
const resp = require("./resp");
const { parseCommand } = require("./parser");

/** Manifest lines look like: file appendonly.aof.1.incr.aof seq 1 type i */
function incrementalFileIn(manifest, baseName) {
  let found = null;
  for (const line of fs.readFileSync(manifest, "utf8").split(/\r\n|\r|\n/)) {
    const words = line.trim().split(/\s+/);
    let name = null;
    let type = null;
    for (let i = 0; i + 1 < words.length; i += 2) {
      if (words[i] === "file") {
        name = words[i + 1];
      } else if (words[i] === "type") {
        type = words[i + 1];
      }
    }
    if (type === "i" && name !== null) {
      found = name; // if there are several, the last one is the newest
    }
  }
  return found !== null ? found : `${baseName}.1.incr.aof`;
}

function replayFrom(file, replay) {
  const data = fs.readFileSync(file);
  let pos = 0;
  try {
    for (;;) {
      const parsed = parseCommand(data, pos);
      if (parsed === null) {
        // A crash can leave half a command at the end. Everything before it still counts.
        return;
      }
      pos = parsed.end;
      if (parsed.args.length > 0) {
        replay(parsed.args);
      }
    }
  } catch (e) {
    console.log(`Stopped replaying the append-only file: ${e.message}`);
  }
}

class Aof {
  constructor(fd, syncEveryWrite) {
    this.fd = fd;
    this.syncEveryWrite = syncEveryWrite;
  }

  /** Sets up the directory, manifest and file if they're missing, and replays whatever is already there. */
  static open(config, replay) {
    const directory = path.join(config.get("dir"), config.get("appenddirname"));
    const baseName = config.get("appendfilename");
    const manifest = path.join(directory, `${baseName}.manifest`);

    let fileName;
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
    return new Aof(fd, (config.get("appendfsync") || "").toLowerCase() === "always");
  }

  append(command) {
    fs.writeSync(this.fd, Buffer.from(resp.bulkArray(command), "latin1"));
    if (this.syncEveryWrite) {
      // "always" means it must be on disk before the client hears back.
      fs.fsyncSync(this.fd);
    }
  }
}

module.exports = { Aof };
