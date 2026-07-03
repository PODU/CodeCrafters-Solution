//! DescribeTopicPartitions (key 75, version 0): the partitions of each topic asked about.

use anyhow::Result;

use crate::broker::Request;
use crate::cluster_metadata::{ClusterMetadata, Topic};
use crate::wire::Writer;

const NO_ERROR: i16 = 0;
const UNKNOWN_TOPIC_OR_PARTITION: i16 = 3;
const NO_TOPIC_ID: [u8; 16] = [0; 16];

pub fn respond(mut request: Request, metadata: &ClusterMetadata) -> Result<Vec<u8>> {
    let body = &mut request.body;
    let mut names = Vec::new();
    for _ in 0..body.compact_array_length()? {
        names.push(body.compact_string()?.unwrap_or_default());
        body.skip_tagged_fields()?;
    }
    // The rest of the request is a partition limit and a paging cursor. We answer everything in one go.
    names.sort(); // the response lists topics alphabetically

    let mut response = Writer::new();
    response.int32(0); // throttle_time_ms
    response.compact_array(&names, |w, name| write_topic(w, name, metadata.topic_named(name)));
    response
        .int8(-1) // next_cursor: null, since there's no next page
        .empty_tagged_fields();
    Ok(response.into_bytes())
}

fn write_topic(response: &mut Writer, name: &str, topic: Option<&Topic>) {
    response
        .int16(if topic.is_some() { NO_ERROR } else { UNKNOWN_TOPIC_OR_PARTITION })
        .compact_string(Some(name))
        .uuid(topic.map_or(&NO_TOPIC_ID, |topic| &topic.id))
        .bool(false); // is_internal
    let partitions = topic.map_or(&[][..], |topic| &topic.partitions[..]);
    response.compact_array(partitions, |w, partition| {
        w.int16(NO_ERROR)
            .int32(partition.index)
            .int32(partition.leader)
            .int32(partition.leader_epoch)
            .compact_int32_array(&partition.replicas)
            .compact_int32_array(&partition.in_sync_replicas)
            .compact_int32_array(&[]) // eligible leader replicas
            .compact_int32_array(&[]) // last known eligible leader replicas
            .compact_int32_array(&[]) // offline replicas
            .empty_tagged_fields();
    });
    response
        .int32(0) // topic_authorized_operations
        .empty_tagged_fields();
}
