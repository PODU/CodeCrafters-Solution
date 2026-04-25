import fs from "fs";

/** Writes all of text to a file descriptor, retrying while a non-blocking pipe is full. */
export function writeAll(fd: number, text: string): void {
  const buffer = Buffer.from(text, "utf8");
  let offset = 0;
  while (offset < buffer.length) {
    try {
      offset += fs.writeSync(fd, buffer, offset, buffer.length - offset);
    } catch (error) {
      if ((error as { code?: string }).code !== "EAGAIN") {
        throw error;
      }
    }
  }
}

export function eprintln(text: string): void {
  writeAll(2, text + "\n");
}

/** Buffers stdout and writes it with fs.writeSync, so nothing is lost when we exit with an error code. */
export class Output {
  private chunks: string[] = [];
  private size = 0;

  println(text: string): void {
    this.chunks.push(text, "\n");
    this.size += text.length + 1;
    if (this.size > 1 << 16) {
      this.flush();
    }
  }

  flush(): void {
    if (this.chunks.length === 0) {
      return;
    }
    const text = this.chunks.join("");
    this.chunks = [];
    this.size = 0;
    writeAll(1, text);
  }
}
