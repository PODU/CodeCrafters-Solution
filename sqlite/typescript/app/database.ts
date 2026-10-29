import { closeSync, openSync, readSync } from "node:fs";
import { BTree } from "./btree.ts";
import { Cursor } from "./cursor.ts";
import { Page } from "./page.ts";
import { decode } from "./records.ts";
import type { Value } from "./values.ts";

export interface SchemaEntry {
  type: string;
  name: string;
  tableName: string;
  rootPage: number;
  sql: string | null;
}

export class DatabaseError extends Error {}

const MAGIC = new TextEncoder().encode("SQLite format 3\0");
const CACHE_SIZE = 256;

/** Read-only. https://www.sqlite.org/fileformat.html */
export class Database {
  readonly pageSize: number;
  readonly usableSize: number; // page size minus the reserved tail bytes
  readonly textEncoding: TextDecoder;

  private readonly file: number;
  // Small LRU: rowid lookups keep hitting the same interior pages. Map keeps
  // insertion order, so re-inserting on hit leaves the LRU entry first.
  private readonly cache = new Map<number, Page>();

  private constructor(file: number, header: Uint8Array) {
    this.file = file;
    for (let i = 0; i < MAGIC.length; i++) {
      if (header[i] !== MAGIC[i]) {
        throw new DatabaseError("file is not a database");
      }
    }
    const size = new Cursor(header, 16).u16();
    this.pageSize = size === 1 ? 65536 : size; // 65536 is stored as 1
    this.usableSize = this.pageSize - header[20]!;
    switch (new Cursor(header, 56).u32()) {
      case 2:
        this.textEncoding = new TextDecoder("utf-16le", { ignoreBOM: true });
        break;
      case 3:
        this.textEncoding = new TextDecoder("utf-16be", { ignoreBOM: true });
        break;
      default:
        this.textEncoding = new TextDecoder("utf-8", { ignoreBOM: true });
    }
  }

  static open(path: string): Database {
    const file = openSync(path, "r");
    try {
      const header = new Uint8Array(100);
      if (readFully(file, header, 0) < header.length) {
        throw new DatabaseError("file is not a database");
      }
      return new Database(file, header);
    } catch (error) {
      closeSync(file);
      throw error;
    }
  }

  // 1-based
  page(number: number): Page {
    const cached = this.cache.get(number);
    if (cached !== undefined) {
      this.cache.delete(number);
      this.cache.set(number, cached);
      return cached;
    }
    const buffer = new Uint8Array(this.pageSize);
    if (readFully(this.file, buffer, (number - 1) * this.pageSize) < buffer.length) {
      throw new DatabaseError(`page ${number} is past the end of the file`);
    }
    const page = new Page(number, buffer);
    this.cache.set(number, page);
    if (this.cache.size > CACHE_SIZE) {
      this.cache.delete(this.cache.keys().next().value!);
    }
    return page;
  }

  // sqlite_schema is a normal table rooted at page 1.
  schema(): SchemaEntry[] {
    const entries: SchemaEntry[] = [];
    new BTree(this).scanTable(1, (_rowid, payload) => {
      const row = decode(payload, this.textEncoding);
      const rootPage = row[3];
      entries.push({
        type: text(row[0]) ?? "",
        name: text(row[1]) ?? "",
        tableName: text(row[2]) ?? "",
        rootPage: typeof rootPage === "bigint" ? Number(rootPage) : 0,
        sql: text(row[4]),
      });
    });
    return entries;
  }

  close(): void {
    closeSync(this.file);
  }
}

// Returns bytes read; short only at EOF.
function readFully(file: number, buffer: Uint8Array, position: number): number {
  let filled = 0;
  while (filled < buffer.length) {
    const n = readSync(file, buffer, filled, buffer.length - filled, position + filled);
    if (n === 0) {
      break;
    }
    filled += n;
  }
  return filled;
}

function text(value: Value | undefined): string | null {
  if (value === null || value === undefined) {
    return null;
  }
  if (typeof value !== "string") {
    throw new DatabaseError("sqlite_schema has a non-text value where text belongs");
  }
  return value;
}
