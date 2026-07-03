//! Produce (key 0, version 11): appends the record batches a producer sends to the partitions' logs.

use std::fs::{self, OpenOptions};
use std::io::Write;
use std::path::Path;
use std::sync::Mutex;

use anyhow::Result;

use crate::broker::Request;
use crate::cluster_metadata::{ClusterMetadata, LOG_FILE_NAME};
use crate::record_batches;
use crate::wire::{Reader, Writer};

const NO_ERROR: i16 = 0;
const UNKNOWN_TOPIC_OR_PARTITION: i16 = 3;

/// Appends are serialized so that concurrent producers never get the same offsets.
static APPEND_LOCK: Mutex<()> = Mutex::new(());

struct PartitionData<'a> {
    index: i32,
    records: Option<&'a [u8]>,
}

struct TopicData<'a> {
    name: String,
    partitions: Vec<PartitionData<'a>>,
}

pub fn respond(mut request: Request, metadata: &ClusterMetadata, log_directory: &Path) -> Result<Vec<u8>> {
    let body = &mut request.body;
    body.compact_string()?; // transactional_id
    body.int16()?; // acks
    body.int32()?; // timeout_ms
    let topics = parse_topics(body)?;

    let mut response = Writer::new();
    response.compact_array_length(topics.len());
    for topic in &topics {
        response.compact_string(Some(topic.name.as_str()));
        response.compact_array_length(topic.partitions.len());
        for partition in &topic.partitions {
            let exists = metadata
                .topic_named(&topic.name)
                .is_some_and(|known| known.partition(partition.index).is_some());
            write_partition_result(&mut response, exists, &topic.name, partition, log_directory)?;
        }
        response.empty_tagged_fields();
    }
    response
        .int32(0) // throttle_time_ms
        .empty_tagged_fields();
    Ok(response.into_bytes())
}

fn write_partition_result(
    response: &mut Writer,
    exists: bool,
    topic_name: &str,
    partition: &PartitionData,
    log_directory: &Path,
) -> Result<()> {
    if exists {
        let base_offset = append(log_directory, topic_name, partition)?;
        response
            .int32(partition.index)
            .int16(NO_ERROR)
            .int64(base_offset)
            .int64(-1) // log_append_time_ms: -1 means the producer's own timestamps were kept
            .int64(0); // log_start_offset: we never delete old records
    } else {
        response
            .int32(partition.index)
            .int16(UNKNOWN_TOPIC_OR_PARTITION)
            .int64(-1) // base_offset
            .int64(-1) // log_append_time_ms
            .int64(-1); // log_start_offset
    }
    response
        .compact_array_length(0) // no per-record errors
        .compact_string(None) // error_message
        .empty_tagged_fields();
    Ok(())
}

/// Appends the batches to the partition's log, numbered to follow on from
/// what's already there, and returns the offset of the first new record.
fn append(log_directory: &Path, topic_name: &str, partition: &PartitionData) -> Result<i64> {
    let _guard = APPEND_LOCK.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
    let directory = log_directory.join(format!("{}-{}", topic_name, partition.index));
    let log = directory.join(LOG_FILE_NAME);
    fs::create_dir_all(&directory)?;
    let base_offset = if log.is_file() { record_batches::next_offset(&fs::read(&log)?) } else { 0 };
    if let Some(records) = partition.records {
        let mut file = OpenOptions::new().create(true).append(true).open(&log)?;
        file.write_all(&record_batches::with_base_offset(records, base_offset))?;
    }
    Ok(base_offset)
}

fn parse_topics<'a>(body: &mut Reader<'a>) -> Result<Vec<TopicData<'a>>> {
    let mut topics = Vec::new();
    for _ in 0..body.compact_array_length()? {
        let name = body.compact_string()?.unwrap_or_default();
        let mut partitions = Vec::new();
        for _ in 0..body.compact_array_length()? {
            let index = body.int32()?;
            let records = body.compact_bytes()?;
            body.skip_tagged_fields()?;
            partitions.push(PartitionData { index, records });
        }
        body.skip_tagged_fields()?;
        topics.push(TopicData { name, partitions });
    }
    Ok(topics)
}
