//! Kafka's on-disk and on-the-wire RecordBatch format (magic version 2).
//! A log file is just batches one after another, each starting with:
//!
//! ```text
//! baseOffset int64, batchLength int32, partitionLeaderEpoch int32, magic int8,
//! crc int32, attributes int16, lastOffsetDelta int32, baseTimestamp int64,
//! maxTimestamp int64, producerId int64, producerEpoch int16, baseSequence int32,
//! recordCount int32, then the records.
//! ```
//!
//! batchLength counts everything after itself, so a batch is batchLength + 12 bytes long.

use anyhow::{Result, bail};

use crate::wire::Reader;

const BASE_OFFSET_AND_LENGTH: usize = 12;
const LAST_OFFSET_DELTA_POSITION: usize = 23;
const RECORDS_POSITION: usize = 61;

pub struct Record {
    #[allow(dead_code)]
    pub key: Option<Vec<u8>>,
    pub value: Option<Vec<u8>>,
}

fn int32_at(log: &[u8], position: usize) -> i32 {
    i32::from_be_bytes(log[position..position + 4].try_into().expect("4 bytes"))
}

fn int64_at(log: &[u8], position: usize) -> i64 {
    i64::from_be_bytes(log[position..position + 8].try_into().expect("8 bytes"))
}

/// Where the batch starting at `position` ends, or None for a half-written batch at the end.
fn batch_end(log: &[u8], position: usize) -> Option<usize> {
    if position + BASE_OFFSET_AND_LENGTH > log.len() {
        return None;
    }
    let batch_length = usize::try_from(int32_at(log, position + 8)).ok()?;
    let end = position + BASE_OFFSET_AND_LENGTH + batch_length;
    (end <= log.len()).then_some(end)
}

pub fn records(log: &[u8]) -> Result<Vec<Record>> {
    let mut records = Vec::new();
    let mut position = 0;
    while let Some(end) = batch_end(log, position) {
        if end < position + RECORDS_POSITION {
            bail!("record batch at {position} is too short");
        }
        let record_count = int32_at(log, position + RECORDS_POSITION - 4);
        let mut reader = Reader::new(&log[position + RECORDS_POSITION..end]);
        for _ in 0..record_count.max(0) {
            records.push(read_record(&mut reader)?);
        }
        position = end;
    }
    Ok(records)
}

/// A record: length, attributes, timestamp and offset deltas, key, value, and headers, mostly as varints.
fn read_record(reader: &mut Reader) -> Result<Record> {
    let length = usize::try_from(reader.varint()?)?;
    let end = reader.position() + length;
    reader.int8()?; // attributes
    reader.varlong()?; // timestamp delta
    reader.varint()?; // offset delta
    let key = read_varint_bytes(reader)?;
    let value = read_varint_bytes(reader)?;
    reader.set_position(end)?; // headers, which we don't need
    Ok(Record { key, value })
}

fn read_varint_bytes(reader: &mut Reader) -> Result<Option<Vec<u8>>> {
    let length = reader.varint()?;
    if length < 0 {
        return Ok(None);
    }
    Ok(Some(reader.bytes(length as usize)?.to_vec()))
}

/// The offset the next appended record will get: one past the last record already in the log.
pub fn next_offset(log: &[u8]) -> i64 {
    let mut next = 0;
    let mut position = 0;
    while let Some(end) = batch_end(log, position) {
        if end < position + LAST_OFFSET_DELTA_POSITION + 4 {
            break;
        }
        let base_offset = int64_at(log, position);
        let last_offset_delta = int32_at(log, position + LAST_OFFSET_DELTA_POSITION);
        next = base_offset + i64::from(last_offset_delta) + 1;
        position = end;
    }
    next
}

/// Copies the batches with their base offsets moved to start at `first_offset`.
/// The CRC only covers bytes from the attributes onwards, so it stays valid.
pub fn with_base_offset(batches: &[u8], first_offset: i64) -> Vec<u8> {
    let mut copy = batches.to_vec();
    let mut offset = first_offset;
    let mut position = 0;
    while let Some(end) = batch_end(&copy, position) {
        if end < position + LAST_OFFSET_DELTA_POSITION + 4 {
            break;
        }
        let last_offset_delta = int32_at(&copy, position + LAST_OFFSET_DELTA_POSITION);
        copy[position..position + 8].copy_from_slice(&offset.to_be_bytes());
        offset += i64::from(last_offset_delta) + 1;
        position = end;
    }
    copy
}
