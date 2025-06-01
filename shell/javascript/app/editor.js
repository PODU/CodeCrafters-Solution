const { STDOUT } = require("./output");

const BELL = "\x07";
const CLEAR_LINE = "\r\x1b[K";

const CTRL_A = 1;
const CTRL_C = 3;
const CTRL_D = 4;
const CTRL_E = 5;
const BACKSPACE = 8;
const TAB = 9;
const NEWLINE = 10;
const RETURN = 13;
const CTRL_U = 21;
const ESCAPE = 27;
const DELETE = 127;

const write = (text) => STDOUT.write(text);
const moveLeft = (columns) => (columns === 0 ? "" : `\x1b[${columns}D`);

/**
 * Hands out stdin one byte at a time without blocking the event loop, which has to keep
 * running so that background jobs get noticed when they exit. Reading is paused while
 * a command runs, so the shell doesn't take input meant for it.
 */
class KeyReader {
  queue = [];
  ended = false;

  constructor() {
    process.stdin.on("data", (chunk) => {
      for (const byte of chunk) this.queue.push(byte);
      this.notify();
    });
    process.stdin.on("end", () => {
      this.ended = true;
      this.notify();
    });
    process.stdin.on("error", () => {
      this.ended = true;
      this.notify();
    });
    process.stdin.pause();
  }

  notify() {
    const wake = this.wake;
    this.wake = undefined;
    wake?.();
  }

  /** The next byte, or -1 at end of input. */
  async next() {
    while (this.queue.length === 0 && !this.ended) {
      process.stdin.resume();
      await new Promise((resolve) => {
        this.wake = resolve;
      });
    }
    return this.queue.length > 0 ? this.queue.shift() : -1;
  }

  pause() {
    process.stdin.pause();
  }
}

/** Raw mode only matters when stdin is a terminal; otherwise it's left alone. */
function setRawMode(raw) {
  const stdin = process.stdin;
  // Node's raw mode also turns off ISIG, so Ctrl-C reaches us as a plain byte.
  if (stdin.isTTY) stdin.setRawMode(raw);
}

/** A small stand-in for readline: typing, cursor keys, history and TAB completion. */
class LineEditor {
  keys = new KeyReader();
  prompt = "";
  line = "";
  cursor = 0;

  constructor(history, completer) {
    this.history = history;
    this.completer = completer;
  }

  /** The next line, or undefined at end of input. */
  async readLine(prompt) {
    // Go raw before showing the prompt, so nothing typed straight away gets echoed by
    // the terminal behind our back.
    setRawMode(true);
    try {
      write(prompt);
      return await this.edit(prompt);
    } finally {
      setRawMode(false);
      this.keys.pause();
    }
  }

  async edit(prompt) {
    this.prompt = prompt;
    this.line = "";
    this.cursor = 0;
    let position = this.history.entries.length;
    let unfinished = "";
    let previousWasTab = false;

    while (true) {
      const key = await this.keys.next();
      if (key === -1) return this.line === "" ? undefined : this.line;
      if (key === NEWLINE || key === RETURN) {
        write("\n");
        return this.line;
      }
      switch (key) {
        case TAB:
          this.complete(previousWasTab);
          break;
        case BACKSPACE:
        case DELETE:
          this.deleteBeforeCursor();
          break;
        case ESCAPE: {
          if ((await this.keys.next()) !== "[".charCodeAt(0)) break;
          const code = String.fromCharCode(await this.keys.next());
          const entries = this.history.entries;
          if (code === "A" && position > 0) {
            if (position === entries.length) unfinished = this.line;
            position--;
            this.replaceLine(entries[position]);
          } else if (code === "B" && position < entries.length) {
            position++;
            this.replaceLine(position === entries.length ? unfinished : entries[position]);
          } else if (code === "C") {
            this.moveCursor(Math.min(this.cursor + 1, this.line.length));
          } else if (code === "D") {
            this.moveCursor(Math.max(this.cursor - 1, 0));
          } else if (code === "H") {
            this.moveCursor(0);
          } else if (code === "F") {
            this.moveCursor(this.line.length);
          } else if (code === "3") {
            await this.keys.next(); // the ~ that ends the Delete key's sequence
            this.deleteAtCursor();
          }
          break;
        }
        case CTRL_A:
          this.moveCursor(0);
          break;
        case CTRL_E:
          this.moveCursor(this.line.length);
          break;
        case CTRL_U:
          this.line = this.line.slice(this.cursor);
          this.cursor = 0;
          this.redraw();
          break;
        case CTRL_C:
          write("^C\n" + prompt);
          this.line = "";
          this.cursor = 0;
          position = this.history.entries.length;
          unfinished = "";
          break;
        case CTRL_D:
          if (this.line === "") {
            write("\n");
            return undefined;
          }
          this.deleteAtCursor();
          break;
        default:
          if (key >= 0x20) this.insert(await this.readCharacter(key));
      }
      previousWasTab = key === TAB;
    }
  }

  /** Non-ASCII characters arrive as several bytes, and the first says how many follow. */
  async readCharacter(first) {
    const extra = first >= 0xf0 ? 3 : first >= 0xe0 ? 2 : first >= 0xc0 ? 1 : 0;
    const bytes = [first];
    for (let i = 0; i < extra; i++) bytes.push(await this.keys.next());
    return Buffer.from(bytes).toString("utf8");
  }

  complete(secondTabInARow) {
    const completion = this.completer.complete(this.line, this.cursor);
    if (completion.replacement !== undefined) {
      this.line = this.line.slice(0, completion.wordStart) + completion.replacement + this.line.slice(this.cursor);
      this.cursor = completion.wordStart + completion.replacement.length;
      this.redraw();
    } else if (secondTabInARow && completion.choices.length > 0) {
      write("\n" + completion.choices.join("  ") + "\n");
      this.redraw();
    } else {
      write(BELL);
    }
  }

  insert(text) {
    this.line = this.line.slice(0, this.cursor) + text + this.line.slice(this.cursor);
    this.cursor += text.length;
    const rest = this.line.slice(this.cursor);
    write(text + rest + moveLeft(rest.length));
  }

  deleteBeforeCursor() {
    if (this.cursor === 0) return;
    this.line = this.line.slice(0, this.cursor - 1) + this.line.slice(this.cursor);
    this.cursor--;
    const rest = this.line.slice(this.cursor);
    write("\b" + rest + " " + moveLeft(rest.length + 1));
  }

  deleteAtCursor() {
    if (this.cursor === this.line.length) return;
    this.line = this.line.slice(0, this.cursor) + this.line.slice(this.cursor + 1);
    const rest = this.line.slice(this.cursor);
    write(rest + " " + moveLeft(rest.length + 1));
  }

  moveCursor(position) {
    if (position < this.cursor) write(moveLeft(this.cursor - position));
    else if (position > this.cursor) write(`\x1b[${position - this.cursor}C`);
    this.cursor = position;
  }

  replaceLine(text) {
    this.line = text;
    this.cursor = text.length;
    this.redraw();
  }

  redraw() {
    write(CLEAR_LINE + this.prompt + this.line + moveLeft(this.line.length - this.cursor));
  }
}

module.exports = { LineEditor };
