const { GitError } = require("./repository");

/**
 * Git's pkt-line framing: four hex digits giving the length (including those
 * four digits), then the data. "0000" is a flush packet that marks the end of
 * a section, and it carries no data.
 */
class PktLineReader {
  constructor(data) {
    this.data = data;
    this.position = 0;
  }

  hasMore() {
    return this.position + 4 <= this.data.length;
  }

  /** The next line's data, or null for a flush packet. */
  next() {
    const length = parseInt(this.data.subarray(this.position, this.position + 4).toString("ascii"), 16);
    if (length === 0) {
      this.position += 4;
      return null;
    }
    if (Number.isNaN(length) || length < 4 || this.position + length > this.data.length) {
      throw new GitError(`malformed pkt-line at byte ${this.position}`);
    }
    const line = this.data.subarray(this.position + 4, this.position + length);
    this.position += length;
    return line;
  }

  /** Whatever comes after the lines read so far. The packfile, after the upload-pack NAK. */
  rest() {
    return this.data.subarray(this.position);
  }
}

function pktLine(text) {
  const data = Buffer.from(text);
  return Buffer.concat([Buffer.from((data.length + 4).toString(16).padStart(4, "0")), data]);
}

const FLUSH = Buffer.from("0000");

module.exports = { PktLineReader, pktLine, FLUSH };
