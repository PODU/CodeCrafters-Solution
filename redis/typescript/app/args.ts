import { ArityError } from "./errors.ts";
import { text } from "./resp.ts";

/**
 * A command's arguments, with the command name at index 0. Asking for one that
 * isn't there throws ArityError, which becomes "wrong number of arguments".
 */
export class Args {
  readonly raw: readonly Buffer[];
  readonly name: string;

  constructor(raw: readonly Buffer[]) {
    this.raw = raw;
    this.name = raw.length > 0 ? text(raw[0]!).toUpperCase() : "";
  }

  static of(...words: string[]): Args {
    return new Args(words.map((word) => Buffer.from(word, "latin1")));
  }

  get length(): number {
    return this.raw.length;
  }

  buf(index: number): Buffer {
    const value = this.raw[index];
    if (value === undefined) {
      throw new ArityError();
    }
    return value;
  }

  str(index: number): string {
    return text(this.buf(index));
  }

  /** Everything from `index` to the end (empty when index == length). */
  bufsFrom(index: number): Buffer[] {
    if (index > this.raw.length) {
      throw new ArityError();
    }
    return this.raw.slice(index);
  }

  strsFrom(index: number): string[] {
    return this.bufsFrom(index).map(text);
  }
}
