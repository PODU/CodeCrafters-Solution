import { Cursor } from "./cursor.js";
import { decode } from "./records.js";
import { compare } from "./values.js";

/**
 * Walks the b-trees that hold tables and indexes.
 *
 * Tables are b+trees keyed by rowid: the rows live in the leaves, and interior
 * cells hold a child page plus the largest rowid in that child. Index entries
 * live in interior cells as well as leaves, so a search has to look at both.
 *
 * Rowids are BigInts, and payloads are Buffers.
 */
export class BTree {
  #database;

  constructor(database) {
    this.#database = database;
  }

  /** Calls visit(rowid, payload) for every row of a table, in rowid order. */
  scanTable(rootPage, visit) {
    const page = this.#database.page(rootPage);
    for (let i = 0; i < page.cellCount(); i++) {
      const cell = page.cell(i);
      if (page.isLeaf()) {
        const size = Number(cell.varint());
        const rowid = cell.varint();
        visit(rowid, this.#readPayload(cell, size, true));
      } else {
        this.scanTable(cell.u32(), visit);
      }
    }
    if (!page.isLeaf()) {
      this.scanTable(page.rightMostPointer(), visit);
    }
  }

  /** Counts rows without decoding any of them. */
  countRows(rootPage) {
    const page = this.#database.page(rootPage);
    if (page.isLeaf()) {
      return page.cellCount();
    }
    let count = this.countRows(page.rightMostPointer());
    for (let i = 0; i < page.cellCount(); i++) {
      count += this.countRows(page.cell(i).u32());
    }
    return count;
  }

  /** Finds one row by rowid, or returns null if there's no such row. */
  findRow(rootPage, rowid) {
    let page = this.#database.page(rootPage);
    while (!page.isLeaf()) {
      // The row is under the first cell whose key is at least the rowid,
      // or under the right-most pointer if every key is smaller.
      let child = page.rightMostPointer();
      let low = 0;
      let high = page.cellCount() - 1;
      while (low <= high) {
        const middle = (low + high) >>> 1;
        const cell = page.cell(middle);
        const leftChild = cell.u32();
        if (cell.varint() >= rowid) {
          child = leftChild;
          high = middle - 1;
        } else {
          low = middle + 1;
        }
      }
      page = this.#database.page(child);
    }

    let low = 0;
    let high = page.cellCount() - 1;
    while (low <= high) {
      const middle = (low + high) >>> 1;
      const cell = page.cell(middle);
      const size = Number(cell.varint());
      const key = cell.varint();
      if (key === rowid) {
        return this.#readPayload(cell, size, true);
      } else if (key < rowid) {
        low = middle + 1;
      } else {
        high = middle - 1;
      }
    }
    return null;
  }

  /**
   * Calls onRowid(rowid) for every index entry whose first column equals key.
   * Entries are sorted, so whole subtrees that are all too small or all too
   * big get skipped without being read.
   */
  searchIndex(rootPage, key, onRowid) {
    const page = this.#database.page(rootPage);
    for (let i = 0; i < page.cellCount(); i++) {
      const cell = page.cell(i);
      const leftChild = page.isLeaf() ? 0 : cell.u32();
      const size = Number(cell.varint());
      const entry = decode(this.#readPayload(cell, size, false), this.#database.textDecoder);
      const cmp = compare(entry[0], key);
      if (cmp < 0) {
        continue; // this entry, and everything to its left, is too small
      }
      if (!page.isLeaf()) {
        this.searchIndex(leftChild, key, onRowid);
      }
      if (cmp > 0) {
        return; // everything from here on is too big
      }
      onRowid(entry.at(-1)); // the last column of an index entry is the rowid
    }
    if (!page.isLeaf()) {
      this.searchIndex(page.rightMostPointer(), key, onRowid);
    }
  }

  /**
   * Reads a cell's payload. A payload too big for its page keeps only its
   * first part here. The rest goes in a chain of overflow pages, each of
   * which starts with the number of the next one.
   */
  #readPayload(cell, size, tableLeaf) {
    const usable = this.#database.usableSize;
    const maxLocal = tableLeaf ? usable - 35 : Math.floor(((usable - 12) * 64) / 255) - 23;
    if (size <= maxLocal) {
      return cell.take(size);
    }

    // How much stays on the page comes from this formula in the file format docs.
    const minLocal = Math.floor(((usable - 12) * 32) / 255) - 23;
    let local = minLocal + ((size - minLocal) % (usable - 4));
    if (local > maxLocal) {
      local = minLocal;
    }

    const payload = Buffer.alloc(size);
    cell.data.copy(payload, 0, cell.position, cell.position + local);
    let filled = local;
    let overflowPage = new Cursor(cell.data, cell.position + local).u32();
    while (filled < size) {
      const overflow = this.#database.page(overflowPage);
      overflowPage = new Cursor(overflow.data, 0).u32();
      const chunk = Math.min(size - filled, usable - 4);
      overflow.data.copy(payload, filled, 4, 4 + chunk);
      filled += chunk;
    }
    return payload;
  }
}
