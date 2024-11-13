import fs from "fs";

/** Writes a whole string to a file descriptor, retrying on partial writes and EAGAIN (non-blocking pipes). */
function writeAll(fd, text) {
  const buffer = Buffer.from(text, "utf8");
  let offset = 0;
  while (offset < buffer.length) {
    try {
      offset += fs.writeSync(fd, buffer, offset, buffer.length - offset);
    } catch (error) {
      if (error.code !== "EAGAIN") throw error;
    }
  }
}

/** Collects stdout in memory; flushed synchronously before exiting, so process.exit can't truncate it. */
export class Output {
  constructor() {
    this.chunks = [];
  }

  println(text) {
    this.chunks.push(text, "\n");
  }

  flush() {
    if (this.chunks.length > 0) {
      writeAll(1, this.chunks.join(""));
      this.chunks = [];
    }
  }
}

export function eprintln(text) {
  writeAll(2, text + "\n");
}
