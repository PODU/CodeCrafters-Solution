// Kafka's on-disk and on-the-wire RecordBatch format (magic version 2).
// A log file is just batches one after another, each starting with:
//
//   baseOffset int64, batchLength int32, partitionLeaderEpoch int32, magic int8,
//   crc int32, attributes int16, lastOffsetDelta int32, baseTimestamp int64,
//   maxTimestamp int64, producerId int64, producerEpoch int16, baseSequence int32,
//   recordCount int32, then the records.
//
// batchLength counts everything after itself, so a batch is batchLength + 12 bytes long.
import { WireReader } from "./wire.ts";

const BASE_OFFSET_AND_LENGTH = 12;
const LAST_OFFSET_DELTA_POSITION = 23;
const RECORDS_POSITION = 61;

export interface LogRecord {
  key: Buffer | null;
  value: Buffer | null;
}

export function records(log: Buffer): LogRecord[] {
  const result: LogRecord[] = [];
  let position = 0;
  while (position + BASE_OFFSET_AND_LENGTH <= log.length) {
    const batchLength = log.readInt32BE(position + 8);
    const batchEnd = position + BASE_OFFSET_AND_LENGTH + batchLength;
    if (batchLength < RECORDS_POSITION - BASE_OFFSET_AND_LENGTH || batchEnd > log.length) {
      break; // a half-written batch at the end of the file
    }
    const recordCount = log.readInt32BE(position + RECORDS_POSITION - 4);
    const body = new WireReader(log, position + RECORDS_POSITION, batchEnd - position - RECORDS_POSITION);
    for (let i = 0; i < recordCount; i++) {
      result.push(readRecord(body));
    }
    position = batchEnd;
  }
  return result;
}

/** A record: length, attributes, timestamp and offset deltas, key, value, and headers, mostly as varints. */
function readRecord(reader: WireReader): LogRecord {
  const length = reader.varint();
  const end = reader.position + length;
  reader.int8(); // attributes
  reader.varint(); // timestamp delta
  reader.varint(); // offset delta
  const keyLength = reader.varint();
  const key = keyLength < 0 ? null : reader.bytes(keyLength);
  const valueLength = reader.varint();
  const value = valueLength < 0 ? null : reader.bytes(valueLength);
  reader.position = end; // headers, which we don't need
  return { key, value };
}

/** The offset the next appended record will get: one past the last record already in the log. */
export function nextOffset(log: Buffer): bigint {
  let next = 0n;
  let position = 0;
  while (position + LAST_OFFSET_DELTA_POSITION + 4 <= log.length) {
    const baseOffset = log.readBigInt64BE(position);
    const batchLength = log.readInt32BE(position + 8);
    const lastOffsetDelta = log.readInt32BE(position + LAST_OFFSET_DELTA_POSITION);
    next = baseOffset + BigInt(lastOffsetDelta) + 1n;
    position += BASE_OFFSET_AND_LENGTH + batchLength;
  }
  return next;
}

/**
 * Copies the batches with their base offsets moved to start at firstOffset.
 * The CRC only covers bytes from the attributes onwards, so it stays valid.
 */
export function withBaseOffset(batches: Buffer, firstOffset: bigint): Buffer {
  const copy = Buffer.from(batches);
  let offset = firstOffset;
  let position = 0;
  while (position + LAST_OFFSET_DELTA_POSITION + 4 <= copy.length) {
    const batchLength = copy.readInt32BE(position + 8);
    const lastOffsetDelta = copy.readInt32BE(position + LAST_OFFSET_DELTA_POSITION);
    copy.writeBigInt64BE(offset, position);
    offset += BigInt(lastOffsetDelta) + 1n;
    position += BASE_OFFSET_AND_LENGTH + batchLength;
  }
  return copy;
}
