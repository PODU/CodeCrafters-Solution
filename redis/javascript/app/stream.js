"use strict";
// The stream value type. IDs are BigInts so that they cover the full 64-bit range.

const LONG_MAX = 2n ** 63n - 1n;

class StreamId {
  constructor(millis, sequence) {
    this.millis = millis;
    this.sequence = sequence;
  }

  compareTo(other) {
    if (this.millis !== other.millis) {
      return this.millis < other.millis ? -1 : 1;
    }
    if (this.sequence !== other.sequence) {
      return this.sequence < other.sequence ? -1 : 1;
    }
    return 0;
  }

  toString() {
    return `${this.millis}-${this.sequence}`;
  }
}

StreamId.ZERO = new StreamId(0n, 0n);
StreamId.MAX = new StreamId(LONG_MAX, LONG_MAX);

class Stream {
  constructor() {
    /** { id: StreamId, fields: string[] } in ID order. */
    this.entries = [];
    this.lastId = StreamId.ZERO;
  }
}

module.exports = { Stream, StreamId, LONG_MAX };
