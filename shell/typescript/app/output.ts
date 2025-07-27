import * as fs from "node:fs";
import type { Writable } from "node:stream";

/** Where a builtin's text goes: the terminal, a file, or the next command's stdin. */
export interface Output {
  write(text: string): void;
  close(): void;
}

/** Writes straight to a descriptor, so it lands before the next prompt does. */
export class FdOutput implements Output {
  private readonly fd: number;
  private readonly owned: boolean;

  constructor(fd: number, owned: boolean) {
    this.fd = fd;
    this.owned = owned;
  }

  write(text: string): void {
    let data = Buffer.from(text, "utf8");
    while (data.length > 0) {
      try {
        data = data.subarray(fs.writeSync(this.fd, data));
      } catch (e) {
        const code = (e as NodeJS.ErrnoException).code;
        if (code !== "EAGAIN") return; // EPIPE and friends: the reader has gone away
      }
    }
  }

  close(): void {
    if (this.owned) fs.closeSync(this.fd);
  }
}

export class StreamOutput implements Output {
  private readonly stream: Writable;

  constructor(stream: Writable) {
    this.stream = stream;
    stream.on("error", () => {}); // the reader may exit before we're done
  }

  write(text: string): void {
    this.stream.write(text);
  }

  close(): void {
    this.stream.end();
  }
}

export class NullOutput implements Output {
  write(): void {}
  close(): void {}
}

export const STDOUT = new FdOutput(1, false);
export const STDERR = new FdOutput(2, false);
