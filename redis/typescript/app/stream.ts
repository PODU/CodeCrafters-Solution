/** A stream entry ID. Both parts are unsigned 63-bit numbers, hence bigint. */
export type StreamId = { readonly millis: bigint; readonly sequence: bigint };

export const ZERO_ID: StreamId = { millis: 0n, sequence: 0n };
export const MAX_ID: StreamId = { millis: 2n ** 63n - 1n, sequence: 2n ** 63n - 1n };

export function compareIds(a: StreamId, b: StreamId): number {
  if (a.millis !== b.millis) {
    return a.millis < b.millis ? -1 : 1;
  }
  return a.sequence < b.sequence ? -1 : a.sequence > b.sequence ? 1 : 0;
}

export function formatId(id: StreamId): string {
  return `${id.millis}-${id.sequence}`;
}

export type StreamEntry = { readonly id: StreamId; readonly fields: readonly Buffer[] };

export class Stream {
  readonly entries: StreamEntry[] = [];
  lastId: StreamId = ZERO_ID;
}
