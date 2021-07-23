import { CommandError } from "./errors.ts";
import { SortedSet } from "./sortedSet.ts";
import { Stream } from "./stream.ts";

/** Strings are Buffers, lists are arrays of Buffers. */
export type Value = Buffer | Buffer[] | SortedSet | Stream;

/**
 * The keyspace. Everything runs on one thread, one command at a time, so like
 * real Redis every command is atomic without any locking.
 */
export class Database {
  private readonly values = new Map<string, Value>();
  private readonly expiresAt = new Map<string, number>();

  // Bumped on every change to a key. WATCH remembers these, and EXEC compares.
  private readonly versions = new Map<string, number>();

  /** The value, or undefined if the key is missing or has expired. */
  get(key: string): Value | undefined {
    const deadline = this.expiresAt.get(key);
    if (deadline !== undefined && deadline <= Date.now()) {
      this.values.delete(key);
      this.expiresAt.delete(key);
    }
    return this.values.get(key);
  }

  getString(key: string): Buffer | undefined {
    const value = this.get(key);
    if (value !== undefined && !Buffer.isBuffer(value)) {
      throw CommandError.wrongType();
    }
    return value;
  }

  getList(key: string): Buffer[] | undefined {
    const value = this.get(key);
    if (value !== undefined && !Array.isArray(value)) {
      throw CommandError.wrongType();
    }
    return value;
  }

  getSortedSet(key: string): SortedSet | undefined {
    const value = this.get(key);
    if (value !== undefined && !(value instanceof SortedSet)) {
      throw CommandError.wrongType();
    }
    return value;
  }

  getStream(key: string): Stream | undefined {
    const value = this.get(key);
    if (value !== undefined && !(value instanceof Stream)) {
      throw CommandError.wrongType();
    }
    return value;
  }

  /** Stores a value and leaves any expiry alone. SET clears it separately. */
  put(key: string, value: Value): void {
    this.values.set(key, value);
    this.touch(key);
  }

  expireAt(key: string, deadline: number | null): void {
    if (deadline === null) {
      this.expiresAt.delete(key);
    } else {
      this.expiresAt.set(key, deadline);
    }
  }

  remove(key: string): boolean {
    const existed = this.get(key) !== undefined;
    this.values.delete(key);
    this.expiresAt.delete(key);
    if (existed) {
      this.touch(key);
    }
    return existed;
  }

  /** Call after changing a value in place, like pushing onto a list. */
  touch(key: string): void {
    this.versions.set(key, this.version(key) + 1);
  }

  version(key: string): number {
    return this.versions.get(key) ?? 0;
  }

  keys(): string[] {
    return [...this.values.keys()].filter((key) => this.get(key) !== undefined);
  }

  typeOf(key: string): string {
    const value = this.get(key);
    if (value === undefined) {
      return "none";
    }
    if (Buffer.isBuffer(value)) {
      return "string";
    }
    if (Array.isArray(value)) {
      return "list";
    }
    return value instanceof SortedSet ? "zset" : "stream";
  }
}
