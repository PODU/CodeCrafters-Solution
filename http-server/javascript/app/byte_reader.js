/**
 * Once this many bytes are waiting unread, the socket is paused until the
 * parser catches up, so a fast client can't make us buffer without limit.
 */
const HIGH_WATER_MARK = 64 * 1024;

/**
 * Turns a socket's "data" events into reads that can be awaited, the way the
 * Java version reads from a blocking InputStream. Each connection gets its own.
 */
export class ByteReader {
  #socket;
  #buffer = Buffer.alloc(0);
  #ended = false;
  #error = null;
  #wake = null;

  constructor(socket) {
    this.#socket = socket;
    socket.on("data", (chunk) => {
      this.#buffer = this.#buffer.length === 0 ? chunk : Buffer.concat([this.#buffer, chunk]);
      if (this.#buffer.length >= HIGH_WATER_MARK) {
        socket.pause();
      }
      this.#notify();
    });
    socket.on("end", () => {
      this.#ended = true;
      this.#notify();
    });
    socket.on("error", (error) => {
      this.#error = error;
      this.#notify();
    });
    // A socket destroyed by the idle timeout closes without "end" or "error".
    socket.on("close", () => {
      if (!this.#ended) {
        this.#error ??= new Error("connection closed");
      }
      this.#notify();
    });
  }

  /**
   * Returns the bytes buffered so far without consuming them, waiting for some
   * if there are none. Returns null at the end of the stream.
   */
  async peek() {
    while (this.#buffer.length === 0) {
      if (this.#error) {
        throw this.#error;
      }
      if (this.#ended) {
        return null;
      }
      this.#socket.resume();
      await new Promise((resolve) => {
        this.#wake = resolve;
      });
    }
    return this.#buffer;
  }

  /** Drops the first count bytes of what peek() returned. */
  consume(count) {
    this.#buffer = this.#buffer.subarray(count);
  }

  /** Reads exactly count bytes. Like Java's readNBytes, the result is shorter only if the stream ended. */
  async read(count) {
    const parts = [];
    let length = 0;
    while (length < count) {
      const available = await this.peek();
      if (available === null) {
        break;
      }
      const part = available.subarray(0, count - length);
      parts.push(part);
      length += part.length;
      this.consume(part.length);
    }
    return Buffer.concat(parts, length);
  }

  #notify() {
    const wake = this.#wake;
    this.#wake = null;
    wake?.();
  }
}
