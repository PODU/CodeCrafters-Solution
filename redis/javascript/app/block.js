"use strict";
// What a blocking command (BLPOP, XREAD BLOCK, WAIT) hands back when it can't
// answer yet. The client stops processing input until the block ends, while
// everyone else carries on. After every change Commands asks each waiting
// block, oldest first, whether it can answer now.

const resp = require("./resp");
const { CommandError } = require("./errors");

class Block {
  /**
   * retry: () => reply or null while it still has to wait.
   * onTimeout: () => the reply once the deadline passes.
   * deadline: epoch milliseconds, or Infinity to wait forever.
   * cleanup: called exactly once, however the block ends.
   */
  constructor({ retry, onTimeout, deadline, cleanup = () => {} }) {
    this.retry = retry;
    this.onTimeout = onTimeout;
    this.deadline = deadline;
    this.cleanup = cleanup;
    this.active = true;
    this.client = null;
    this.timer = null;
  }

  /** retry(), with errors (like WRONGTYPE once a key changes type) turned into replies. */
  attempt() {
    try {
      return this.retry();
    } catch (e) {
      if (e instanceof CommandError) {
        return resp.error(e.message);
      }
      throw e;
    }
  }
}

module.exports = { Block };
