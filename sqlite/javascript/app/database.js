import fs from "node:fs";

import { BTree } from "./btree.js";
import { Cursor } from "./cursor.js";
import { Page } from "./page.js";
import { decode } from "./records.js";

const MAGIC = Buffer.from("SQLite format 3\0", "latin1");
const CACHE_SIZE = 256;

/**
 * A SQLite database file, opened read-only. See https://www.sqlite.org/fileformat.html
 *
 * schema() returns the rows of sqlite_schema, one per table, index, view or trigger:
 *   { type, name, tableName, rootPage, sql }
 */
export class Database {
  #fd;
  // Lookups by rowid keep coming back to the same few interior pages, so keep
  // the most recently used pages around. A Map remembers insertion order, so
  // moving a page to the end on every use makes the first one the least recent.
  #cache = new Map();

  constructor(fd, header) {
    this.#fd = fd;
    if (!header.subarray(0, MAGIC.length).equals(MAGIC)) {
      throw new Error("file is not a database");
    }
    const size = new Cursor(header, 16).u16();
    this.pageSize = size === 1 ? 65536 : size; // 65536 doesn't fit in two bytes, so it's stored as 1
    /** The page size minus the bytes some extensions reserve at the end of each page. */
    this.usableSize = this.pageSize - header[20];
    // ignoreBOM keeps a byte-order mark in the text, rather than quietly dropping it.
    const encoding = { 2: "utf-16le", 3: "utf-16be" }[new Cursor(header, 56).u32()] ?? "utf-8";
    this.textDecoder = new TextDecoder(encoding, { ignoreBOM: true });
  }

  static open(path) {
    const fd = fs.openSync(path, "r");
    try {
      const header = Buffer.alloc(100);
      if (readFully(fd, header, 0) < header.length) {
        throw new Error("file is not a database");
      }
      return new Database(fd, header);
    } catch (error) {
      fs.closeSync(fd);
      throw error;
    }
  }

  /** Pages are numbered from 1. */
  page(number) {
    const cached = this.#cache.get(number);
    if (cached) {
      this.#cache.delete(number);
      this.#cache.set(number, cached);
      return cached;
    }
    const buffer = Buffer.alloc(this.pageSize);
    if (readFully(this.#fd, buffer, (number - 1) * this.pageSize) < buffer.length) {
      throw new Error(`page ${number} is past the end of the file`);
    }
    const page = new Page(number, buffer);
    this.#cache.set(number, page);
    if (this.#cache.size > CACHE_SIZE) {
      this.#cache.delete(this.#cache.keys().next().value);
    }
    return page;
  }

  /** sqlite_schema is an ordinary table whose b-tree is rooted at page 1. */
  schema() {
    const entries = [];
    new BTree(this).scanTable(1, (rowid, payload) => {
      const row = decode(payload, this.textDecoder);
      entries.push({
        type: row[0],
        name: row[1],
        tableName: row[2],
        rootPage: row[3] === null ? 0 : Number(row[3]),
        sql: row[4],
      });
    });
    return entries;
  }

  close() {
    fs.closeSync(this.#fd);
  }
}

/** Keeps reading until buffer is full or the file ends. Returns how many bytes it got. */
function readFully(fd, buffer, start) {
  let filled = 0;
  while (filled < buffer.length) {
    const read = fs.readSync(fd, buffer, filled, buffer.length - filled, start + filled);
    if (read === 0) {
      break;
    }
    filled += read;
  }
  return filled;
}
