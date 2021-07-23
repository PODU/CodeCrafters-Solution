/**
 * Builds replies in the Redis wire format. Everything is a Buffer, so any bytes a
 * client sends come back out untouched. Keys, members and channel names are kept as
 * Latin-1 strings (one char per byte), which makes them usable as Map keys.
 */

export type Bulk = Buffer | string;

export function bytes(text: string): Buffer {
  return Buffer.from(text, "latin1");
}

export function text(data: Buffer): string {
  return data.toString("latin1");
}

export function simple(message: string): Buffer {
  return bytes(`+${message}\r\n`);
}

export function error(message: string): Buffer {
  return bytes(`-${message}\r\n`);
}

export function integer(value: number | bigint): Buffer {
  return bytes(`:${value}\r\n`);
}

export function bulk(value: Bulk | null | undefined): Buffer {
  if (value === null || value === undefined) {
    return NULL_BULK;
  }
  const data = typeof value === "string" ? bytes(value) : value;
  return Buffer.concat([bytes(`$${data.length}\r\n`), data, CRLF]);
}

export function array(items: readonly Buffer[]): Buffer {
  return Buffer.concat([bytes(`*${items.length}\r\n`), ...items]);
}

/** An array of bulk strings. That's also exactly how a command looks on the wire. */
export function bulkArray(items: readonly Bulk[]): Buffer {
  return array(items.map(bulk));
}

export function isError(reply: Buffer | null): boolean {
  return reply !== null && reply.length > 0 && reply[0] === 0x2d; // '-'
}

const CRLF = bytes("\r\n");
export const OK = simple("OK");
export const NULL_BULK = bytes("$-1\r\n");
export const NULL_ARRAY = bytes("*-1\r\n");
export const EMPTY_ARRAY = bytes("*0\r\n");
