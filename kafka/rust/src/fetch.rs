//! Fetch (key 1, version 16): hands back what's stored in the partitions a consumer asks for.

use std::fs;
use std::path::Path;

use anyhow::Result;

use crate::broker::Request;
use crate::cluster_metadata::{ClusterMetadata, LOG_FILE_NAME, Topic};
use crate::record_batches;
use crate::wire::{Reader, Writer};

const NO_ERROR: i16 = 0;
const UNKNOWN_TOPIC_ID: i16 = 100;

struct PartitionRequest {
    index: i32,
    #[allow(dead_code)]
    fetch_offset: i64,
}

struct TopicRequest {
    topic_id: [u8; 16],
    partitions: Vec<PartitionRequest>,
}

pub fn respond(mut request: Request, metadata: &ClusterMetadata, log_directory: &Path) -> Result<Vec<u8>> {
    let topics = parse_topics(&mut request.body)?;

    let mut response = Writer::new();
    response
        .int32(0) // throttle_time_ms
        .int16(NO_ERROR)
        .int32(0); // session_id: we don't do fetch sessions
    response.compact_array_length(topics.len());
    for topic_request in &topics {
        let topic = metadata.topic_with_id(&topic_request.topic_id);
        response.uuid(&topic_request.topic_id);
        response.compact_array_length(topic_request.partitions.len());
        for partition in &topic_request.partitions {
            write_partition(&mut response, topic, partition, log_directory)?;
        }
        response.empty_tagged_fields();
    }
    response.empty_tagged_fields();
    Ok(response.into_bytes())
}

fn write_partition(
    response: &mut Writer,
    topic: Option<&Topic>,
    partition: &PartitionRequest,
    log_directory: &Path,
) -> Result<()> {
    let Some(topic) = topic else {
        response
            .int32(partition.index)
            .int16(UNKNOWN_TOPIC_ID)
            .int64(-1) // high watermark
            .int64(-1) // last stable offset
            .int64(-1) // log start offset
            .compact_array_length(0) // no aborted transactions
            .int32(-1) // preferred read replica
            .compact_bytes(Some(&[][..]))
            .empty_tagged_fields();
        return Ok(());
    };

    // The log on disk already holds whole record batches, in exactly the format
    // the response wants, so they're sent back byte for byte.
    let log = log_directory
        .join(format!("{}-{}", topic.name, partition.index))
        .join(LOG_FILE_NAME);
    let records = if log.is_file() { fs::read(&log)? } else { Vec::new() };
    let high_watermark = record_batches::next_offset(&records);
    response
        .int32(partition.index)
        .int16(NO_ERROR)
        .int64(high_watermark)
        .int64(high_watermark) // last stable offset: no transactions here, so the same
        .int64(0) // log start offset
        .compact_array_length(0) // no aborted transactions
        .int32(-1) // preferred read replica: none, read from us
        .compact_bytes(Some(records.as_slice()))
        .empty_tagged_fields();
    Ok(())
}

fn parse_topics(body: &mut Reader) -> Result<Vec<TopicRequest>> {
    body.int32()?; // max_wait_ms
    body.int32()?; // min_bytes
    body.int32()?; // max_bytes
    body.int8()?; // isolation_level
    body.int32()?; // session_id
    body.int32()?; // session_epoch

    let mut topics = Vec::new();
    for _ in 0..body.compact_array_length()? {
        let topic_id = body.uuid()?;
        let mut partitions = Vec::new();
        for _ in 0..body.compact_array_length()? {
            let index = body.int32()?;
            body.int32()?; // current_leader_epoch
            let fetch_offset = body.int64()?;
            body.int32()?; // last_fetched_epoch
            body.int64()?; // log_start_offset
            body.int32()?; // partition_max_bytes
            body.skip_tagged_fields()?;
            partitions.push(PartitionRequest { index, fetch_offset });
        }
        body.skip_tagged_fields()?;
        topics.push(TopicRequest { topic_id, partitions });
    }
    // Forgotten topics and the rack ID follow. They don't affect what we send back.
    Ok(topics)
}
