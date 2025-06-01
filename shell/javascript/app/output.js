const fs = require("node:fs");

// Where a builtin's text goes: the terminal (FdOutput), a file (FdOutput), the next
// command's stdin (StreamOutput) or nowhere (NullOutput). Each has write(text) and close().

/** Writes straight to a descriptor, so it lands before the next prompt does. */
class FdOutput {

  constructor(fd, owned) {
    this.fd = fd;
    this.owned = owned;
  }

  write(text) {
    let data = Buffer.from(text, "utf8");
    while (data.length > 0) {
      try {
        data = data.subarray(fs.writeSync(this.fd, data));
      } catch (e) {
        const code = e.code;
        if (code !== "EAGAIN") return; // EPIPE and friends: the reader has gone away
      }
    }
  }

  close() {
    if (this.owned) fs.closeSync(this.fd);
  }
}

/** Feeds a child process's stdin pipe. */
class StreamOutput {

  constructor(stream) {
    this.stream = stream;
    stream.on("error", () => {}); // the reader may exit before we're done
  }

  write(text) {
    this.stream.write(text);
  }

  close() {
    this.stream.end();
  }
}

/** Swallows output, for a builtin whose output nobody reads. */
class NullOutput {
  write() {}
  close() {}
}

const STDOUT = new FdOutput(1, false);
const STDERR = new FdOutput(2, false);

module.exports = { FdOutput, StreamOutput, NullOutput, STDOUT, STDERR };
