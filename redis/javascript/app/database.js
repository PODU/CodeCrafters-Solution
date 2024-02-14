"use strict";
// The keyspace. Commands run one at a time on Node's single thread, so each is atomic.

const { CommandError } = require("./errors");
const { SortedSet } = require("./sortedset");
const { Stream } = require("./stream");

/** "string", "list", "zset" or "stream": the names TYPE reports. */
function kindOf(value) {
  if (typeof value === "string") {
    return "string";
  }
  if (Array.isArray(value)) {
    return "list";
  }
  if (value instanceof SortedSet) {
    return "zset";
  }
  return value instanceof Stream ? "stream" : "unknown";
}

class Database {
  constructor() {
    this.values = new Map();
    this.expiresAt = new Map();
    // Bumped on every change to a key. WATCH remembers these, and EXEC compares.
    this.versions = new Map();
    // Set by every change, so blocked clients know to look again.
    this.dirty = false;
  }

  /** The value, or null if the key is missing or has expired. */
  get(key) {
    const deadline = this.expiresAt.get(key);
    if (deadline !== undefined && deadline <= Date.now()) {
      this.values.delete(key);
      this.expiresAt.delete(key);
    }
    const value = this.values.get(key);
    return value === undefined ? null : value;
  }

  /** Same as get(key), but complains if the key holds some other kind of value. */
  getTyped(key, kind) {
    const value = this.get(key);
    if (value !== null && kindOf(value) !== kind) {
      throw CommandError.wrongType();
    }
    return value;
  }

  /** Stores a value and leaves any expiry alone. SET clears it separately. */
  put(key, value) {
    this.values.set(key, value);
    this.touch(key);
  }

  /** deadline in epoch milliseconds, or null for none. */
  expireAt(key, deadline) {
    if (deadline === null) {
      this.expiresAt.delete(key);
    } else {
      this.expiresAt.set(key, deadline);
    }
  }

  remove(key) {
    const existed = this.get(key) !== null;
    this.values.delete(key);
    this.expiresAt.delete(key);
    if (existed) {
      this.touch(key);
    }
    return existed;
  }

  /** Call after changing a value in place, like pushing onto a list. */
  touch(key) {
    this.versions.set(key, (this.versions.get(key) || 0) + 1);
    this.dirty = true;
  }

  version(key) {
    return this.versions.get(key) || 0;
  }

  keys() {
    return [...this.values.keys()].filter((key) => this.get(key) !== null);
  }

  typeOf(key) {
    const value = this.get(key);
    return value === null ? "none" : kindOf(value);
  }
}

module.exports = { Database };
