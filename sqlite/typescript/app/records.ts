import { Cursor } from "./cursor.ts";
import type { Value } from "./values.ts";

// https://www.sqlite.org/fileformat.html#record_format
export function decode(payload: Uint8Array, textEncoding: TextDecoder): Value[] {
  const header = new Cursor(payload, 0);
  const headerSize = Number(header.varint()); // includes this varint itself
  const serialTypes: number[] = [];
  while (header.position < headerSize) {
    serialTypes.push(Number(header.varint()));
  }

  const body = new Cursor(payload, headerSize);
  return serialTypes.map((serialType) => readValue(body, serialType, textEncoding));
}

function readValue(body: Cursor, serialType: number, textEncoding: TextDecoder): Value {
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
      const bytes = body.take(8);
      return new DataView(bytes.buffer, bytes.byteOffset, 8).getFloat64(0);
    }
    case 8:
      return 0n; // 8 and 9 are the constants 0 and 1, with no body bytes
    case 9:
      return 1n;
    case 10:
    case 11:
      throw new Error(`reserved serial type ${serialType}`);
    default:
      // >= 12: even is blob, odd is text.
      if (serialType % 2 === 0) {
        return body.take((serialType - 12) / 2);
      }
      return textEncoding.decode(body.take((serialType - 13) / 2));
  }
}
