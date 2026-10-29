import { Cursor } from "./cursor.ts";
import type { Database } from "./database.ts";
import { decode } from "./records.ts";
import { compare, type Value } from "./values.ts";

export type RowVisitor = (rowid: bigint, payload: Uint8Array) => void;

/**
 * Table b-trees are b+trees keyed by rowid: rows are only in leaves, interior
 * cells are (child page, max rowid in child). Index b-trees store entries in
 * interior cells too, so searches have to check both.
 */
export class BTree {
  private readonly database: Database;

  constructor(database: Database) {
    this.database = database;
  }

  scanTable(rootPage: number, visitor: RowVisitor): void {
    const page = this.database.page(rootPage);
    for (let i = 0; i < page.cellCount(); i++) {
      const cell = page.cell(i);
      if (page.isLeaf()) {
        const size = cell.varint();
        const rowid = cell.varint();
        visitor(rowid, this.readPayload(cell, size, true));
      } else {
        this.scanTable(cell.u32(), visitor);
      }
    }
    if (!page.isLeaf()) {
      this.scanTable(page.rightMostPointer(), visitor);
    }
  }

  countRows(rootPage: number): number {
    const page = this.database.page(rootPage);
    if (page.isLeaf()) {
      return page.cellCount();
    }
    let count = this.countRows(page.rightMostPointer());
    for (let i = 0; i < page.cellCount(); i++) {
      count += this.countRows(page.cell(i).u32());
    }
    return count;
  }

  findRow(rootPage: number, rowid: bigint): Uint8Array | null {
    let page = this.database.page(rootPage);
    while (!page.isLeaf()) {
      // Descend into the first cell whose key >= rowid, else the right-most pointer.
      let child = page.rightMostPointer();
      let lo = 0;
      let hi = page.cellCount() - 1;
      while (lo <= hi) {
        const mid = (lo + hi) >>> 1;
        const cell = page.cell(mid);
        const leftChild = cell.u32();
        if (cell.varint() >= rowid) {
          child = leftChild;
          hi = mid - 1;
        } else {
          lo = mid + 1;
        }
      }
      page = this.database.page(child);
    }

    let lo = 0;
    let hi = page.cellCount() - 1;
    while (lo <= hi) {
      const mid = (lo + hi) >>> 1;
      const cell = page.cell(mid);
      const size = cell.varint();
      const key = cell.varint();
      if (key === rowid) {
        return this.readPayload(cell, size, true);
      }
      if (key < rowid) {
        lo = mid + 1;
      } else {
        hi = mid - 1;
      }
    }
    return null;
  }

  // Calls back with the rowid of every entry whose first column equals key,
  // skipping subtrees that are entirely below or above it.
  searchIndex(rootPage: number, key: Value, rowids: (rowid: bigint) => void): void {
    const page = this.database.page(rootPage);
    for (let i = 0; i < page.cellCount(); i++) {
      const cell = page.cell(i);
      const leftChild = page.isLeaf() ? 0 : cell.u32();
      const size = cell.varint();
      const entry = decode(this.readPayload(cell, size, false), this.database.textEncoding);
      const cmp = compare(entry[0] ?? null, key);
      if (cmp < 0) {
        continue; // this entry and its left subtree are too small
      }
      if (!page.isLeaf()) {
        this.searchIndex(leftChild, key, rowids);
      }
      if (cmp > 0) {
        return;
      }
      const rowid = entry[entry.length - 1]; // rowid is always the last column
      if (typeof rowid !== "bigint") {
        throw new Error(`index entry on page ${page.number} doesn't end in a rowid`);
      }
      rowids(rowid);
    }
    if (!page.isLeaf()) {
      this.searchIndex(page.rightMostPointer(), key, rowids);
    }
  }

  // Oversized payloads spill into a chain of overflow pages; each one starts
  // with the next page number.
  private readPayload(cell: Cursor, sizeVarint: bigint, tableLeaf: boolean): Uint8Array {
    const size = Number(sizeVarint);
    const usable = this.database.usableSize;
    const maxLocal = tableLeaf ? usable - 35 : Math.floor(((usable - 12) * 64) / 255) - 23;
    if (size <= maxLocal) {
      return cell.take(size);
    }

    // Local size formula from the file format spec (section 1.6).
    const minLocal = Math.floor(((usable - 12) * 32) / 255) - 23;
    let local = minLocal + ((size - minLocal) % (usable - 4));
    if (local > maxLocal) {
      local = minLocal;
    }

    const payload = new Uint8Array(size);
    payload.set(cell.data.subarray(cell.position, cell.position + local), 0);
    let filled = local;
    let overflowPage = new Cursor(cell.data, cell.position + local).u32();
    while (filled < size) {
      const overflow = this.database.page(overflowPage);
      overflowPage = new Cursor(overflow.data, 0).u32();
      const chunk = Math.min(size - filled, usable - 4);
      payload.set(overflow.data.subarray(4, 4 + chunk), filled);
      filled += chunk;
    }
    return payload;
  }
}
