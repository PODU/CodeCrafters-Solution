import { Cursor } from "./cursor.js";

/**
 * The record format, which is how SQLite stores a row: a header listing each
 * column's "serial type", then the column values back to back.
 * https://www.sqlite.org/fileformat.html#record_format
 *
 * Values come back as null, BigInt (integers), Number (reals), string or Buffer (blobs).
 */
export function decode(payload, textDecoder) {
  const header = new Cursor(payload, 0);
  const headerSize = Number(header.varint()); // this count includes the varint itself
  const serialTypes = [];
  while (header.position < headerSize) {
    serialTypes.push(Number(header.varint()));
  }

  const body = new Cursor(payload, headerSize);
  return serialTypes.map((serialType) => readValue(body, serialType, textDecoder));
}

function readValue(body, serialType, textDecoder) {
  switch (Math.min(serialType, 12)) {
    case 0:
      return null;
    case 1:
      return body.signed(1);
    case 2:
      return body.signed(2);
    case 3:
      return body.signed(3);
    case 4:
      return body.signed(4);
    case 5:
      return body.signed(6);
    case 6:
      return body.signed(8);
    case 7: {
      const value = body.data.readDoubleBE(body.position);
      body.position += 8;
      return value;
    }
    case 8:
      return 0n; // the constants 0 and 1 take no space in the body at all
    case 9:
      return 1n;
    case 10:
    case 11:
      throw new Error(`reserved serial type ${serialType}`);
    default:
      // From 12 up: even numbers are blobs, odd numbers are text.
      if (serialType % 2 === 0) {
        return body.take((serialType - 12) / 2);
      }
      return textDecoder.decode(body.take((serialType - 13) / 2));
  }
}
