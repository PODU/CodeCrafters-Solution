const fs = require("node:fs");

class History {
  entries = [];
  // Entries before this index are already on disk, so `history -a` skips them.
  saved = 0;

  add(line) {
    this.entries.push(line);
  }

  clear() {
    this.entries = [];
    this.saved = 0;
  }

  /** The most recent entries, numbered from 1 over the whole history. */
  format(limit) {
    const start = Math.max(0, this.entries.length - limit);
    let text = "";
    for (let i = start; i < this.entries.length; i++) {
      text += `${String(i + 1).padStart(5)}  ${this.entries[i]}\n`;
    }
    return text;
  }

  readFrom(path) {
    const lines = fs.readFileSync(path, "utf8").split(/\r?\n/);
    this.entries.push(...lines.filter((line) => line.trim() !== ""));
  }

  writeTo(path) {
    fs.writeFileSync(path, this.entries.map((entry) => entry + "\n").join(""));
    this.saved = this.entries.length;
  }

  appendUnsavedTo(path) {
    fs.appendFileSync(path, this.entries.slice(this.saved).map((entry) => entry + "\n").join(""));
    this.saved = this.entries.length;
  }

  /** A missing HISTFILE just means starting with no history. */
  loadAtStartup(path) {
    try {
      this.readFrom(path);
    } catch {
      // normal on a first run; the file gets created on the way out
    }
    this.saved = this.entries.length;
  }
}

module.exports = { History };
