import { Cursor } from "./cursor.ts";

export const INTERIOR_INDEX = 0x02;
export const INTERIOR_TABLE = 0x05;
export const LEAF_INDEX = 0x0a;
export const LEAF_TABLE = 0x0d;

// Page header, then 2-byte cell pointers; cells grow from the end of the page.
// On page 1 the 100-byte file header comes first.
export class Page {
  readonly number: number;
  readonly data: Uint8Array;
  private readonly header: number;

  constructor(number: number, data: Uint8Array) {
    this.number = number;
    this.data = data;
    this.header = number === 1 ? 100 : 0;
  }

  type(): number {
    return this.data[this.header]!;
  }

  isLeaf(): boolean {
    return this.type() === LEAF_TABLE || this.type() === LEAF_INDEX;
  }

  cellCount(): number {
    return new Cursor(this.data, this.header + 3).u16();
  }

  rightMostPointer(): number {
    return new Cursor(this.data, this.header + 8).u32();
  }

  // Relative to the start of the page, even on page 1.
  cellOffset(i: number): number {
    const headerSize = this.isLeaf() ? 8 : 12;
    return new Cursor(this.data, this.header + headerSize + 2 * i).u16();
  }

  cell(i: number): Cursor {
    return new Cursor(this.data, this.cellOffset(i));
  }
}
