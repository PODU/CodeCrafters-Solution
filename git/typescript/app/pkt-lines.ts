import { GitError } from "./repository.ts";

/**
 * Git's pkt-line framing: four hex digits giving the length (including those
 * four digits), then the data. "0000" is a flush packet that marks the end of
 * a section, and it carries no data.
 */
export class PktLineReader {
  private readonly data: Buffer;
  private position = 0;

  constructor(data: Buffer) {
    this.data = data;
  }

  hasMore(): boolean {
    return this.position + 4 <= this.data.length;
  }

  /** null for a flush packet. */
  next(): Buffer | null {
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
  rest(): Buffer {
    return this.data.subarray(this.position);
  }
}

export function pktLine(text: string): Buffer {
  const data = Buffer.from(text);
  return Buffer.concat([Buffer.from((data.length + 4).toString(16).padStart(4, "0")), data]);
}

export const FLUSH = Buffer.from("0000");
