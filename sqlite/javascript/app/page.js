import { Cursor } from "./cursor.js";

export const INTERIOR_INDEX = 0x02;
export const INTERIOR_TABLE = 0x05;
export const LEAF_INDEX = 0x0a;
export const LEAF_TABLE = 0x0d;

/**
 * One b-tree page. The page header comes first, then an array of 2-byte
 * pointers to the cells, which live at the far end of the page.
 * Page 1 is special: the 100-byte file header sits in front of its page header.
 */
export class Page {
  #header;

  constructor(number, data) {
    this.number = number;
    this.data = data;
    this.#header = number === 1 ? 100 : 0;
  }

  type() {
    return this.data[this.#header];
  }

  isLeaf() {
    return this.type() === LEAF_TABLE || this.type() === LEAF_INDEX;
  }

  cellCount() {
    return new Cursor(this.data, this.#header + 3).u16();
  }

  /** Interior pages point at one more child than they have cells: the right-most one. */
  rightMostPointer() {
    return new Cursor(this.data, this.#header + 8).u32();
  }

  /** Where cell i starts, counted from the start of the page (even on page 1). */
  cellOffset(i) {
    const headerSize = this.isLeaf() ? 8 : 12;
    return new Cursor(this.data, this.#header + headerSize + 2 * i).u16();
  }

  cell(i) {
    return new Cursor(this.data, this.cellOffset(i));
  }
}
