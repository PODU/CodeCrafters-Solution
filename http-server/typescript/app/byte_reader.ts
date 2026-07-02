import type { Socket } from "node:net";

// Pause the socket past this so a fast client can't fill memory.
const HIGH_WATER = 64 * 1024;

export interface Line {
  bytes: Buffer;
  complete: boolean; // false if EOF or the length limit hit before a newline
}

// Pull-style reads over a socket's "data" events, like a blocking reader.
export class ByteReader {
  private buffer: Buffer = Buffer.alloc(0);
  private ended = false;
  private failure: Error | null = null;
  private waiting: (() => void) | null = null;

  constructor(private readonly socket: Socket) {
    socket.on("data", (chunk: Buffer) => {
      this.buffer = this.buffer.length === 0 ? chunk : Buffer.concat([this.buffer, chunk]);
      if (this.buffer.length >= HIGH_WATER) {
        socket.pause();
      }
      this.notify();
    });
    socket.on("end", () => {
      this.ended = true;
      this.notify();
    });
    socket.on("error", (error: Error) => {
      this.failure = error;
      this.notify();
    });
    socket.on("close", () => {
      this.ended = true;
      this.notify();
    });
  }

  // Consumes through "\n" and returns what precedes it. If more than maxLength
  // bytes arrive without one, the (incomplete) result is longer than maxLength,
  // which lets the caller distinguish that from EOF.
  async readLine(maxLength: number): Promise<Line> {
    while (true) {
      const newline = this.buffer.subarray(0, maxLength + 1).indexOf(0x0a);
      if (newline >= 0) {
        const bytes = this.buffer.subarray(0, newline);
        this.buffer = this.buffer.subarray(newline + 1);
        return { bytes, complete: true };
      }
      if (this.buffer.length > maxLength) {
        return { bytes: this.buffer.subarray(0, maxLength + 1), complete: false };
      }
      if (!(await this.fill())) {
        const bytes = this.buffer;
        this.buffer = Buffer.alloc(0);
        return { bytes, complete: false };
      }
    }
  }

  // May return fewer bytes on EOF.
  async readBytes(length: number): Promise<Buffer> {
    const parts: Buffer[] = [];
    let remaining = length;
    while (remaining > 0) {
      if (this.buffer.length === 0 && !(await this.fill())) {
        break;
      }
      const part = this.buffer.subarray(0, remaining);
      this.buffer = this.buffer.subarray(part.length);
      parts.push(part);
      remaining -= part.length;
    }
    return Buffer.concat(parts);
  }

  // false on EOF
  private async fill(): Promise<boolean> {
    const before = this.buffer.length;
    while (this.buffer.length === before) {
      if (this.failure !== null) {
        throw this.failure;
      }
      if (this.ended) {
        return false;
      }
      this.socket.resume();
      await new Promise<void>((resolve) => {
        this.waiting = resolve;
      });
    }
    return true;
  }

  private notify(): void {
    const waiting = this.waiting;
    this.waiting = null;
    waiting?.();
  }
}
