//! What the cluster knows about its topics, read from the __cluster_metadata log.
//! That log is a series of record batches, and each record's value is one
//! metadata change: a topic was created, a partition was assigned, and so on.
//! The schemas live in Kafka's source, under metadata/src/main/resources/common/metadata.

use std::collections::HashMap;
use std::fs;
use std::path::Path;

use anyhow::Result;

use crate::record_batches;
use crate::wire::Reader;

const TOPIC_RECORD: i8 = 2;
const PARTITION_RECORD: i8 = 3;

pub const LOG_FILE_NAME: &str = "00000000000000000000.log";

pub struct Partition {
    pub index: i32,
    pub leader: i32,
    pub leader_epoch: i32,
    pub replicas: Vec<i32>,
    pub in_sync_replicas: Vec<i32>,
}

pub struct Topic {
    pub name: String,
    pub id: [u8; 16],
    pub partitions: Vec<Partition>,
}

impl Topic {
    pub fn partition(&self, index: i32) -> Option<&Partition> {
        self.partitions.iter().find(|partition| partition.index == index)
    }
}

#[derive(Default)]
pub struct ClusterMetadata {
    topics_by_name: HashMap<String, Topic>,
    names_by_id: HashMap<[u8; 16], String>,
}

impl ClusterMetadata {
    /// A missing log just means a cluster with no topics yet.
    pub fn load(log_directory: &Path) -> Result<Self> {
        let log = log_directory.join("__cluster_metadata-0").join(LOG_FILE_NAME);
        let mut metadata = Self::default();
        if log.is_file() {
            metadata.read(&fs::read(log)?)?;
        }
        Ok(metadata)
    }

    pub fn topic_named(&self, name: &str) -> Option<&Topic> {
        self.topics_by_name.get(name)
    }

    pub fn topic_with_id(&self, id: &[u8; 16]) -> Option<&Topic> {
        self.names_by_id.get(id).and_then(|name| self.topics_by_name.get(name))
    }

    fn read(&mut self, log: &[u8]) -> Result<()> {
        let mut partition_records = Vec::new();
        for record in record_batches::records(log)? {
            let Some(value) = record.value.filter(|value| value.len() >= 3) else {
                continue;
            };
            let mut reader = Reader::new(&value);
            reader.int8()?; // frame version
            let record_type = reader.int8()?;
            reader.int8()?; // record version
            match record_type {
                TOPIC_RECORD => {
                    let name = reader.compact_string()?.unwrap_or_default();
                    let id = reader.uuid()?;
                    self.names_by_id.insert(id, name.clone());
                    self.topics_by_name.insert(name.clone(), Topic { name, id, partitions: Vec::new() });
                }
                PARTITION_RECORD => partition_records.push(value),
                _ => {}
            }
        }
        // Partitions name their topic by ID, so they're matched up once every topic is known.
        for value in &partition_records {
            self.add_partition(value)?;
        }
        for topic in self.topics_by_name.values_mut() {
            topic.partitions.sort_by_key(|partition| partition.index);
        }
        Ok(())
    }

    fn add_partition(&mut self, value: &[u8]) -> Result<()> {
        let mut reader = Reader::new(value);
        reader.int8()?; // frame version
        reader.int8()?; // type
        reader.int8()?; // record version
        let index = reader.int32()?;
        let topic_id = reader.uuid()?;
        let replicas = int32_array(&mut reader)?;
        let in_sync_replicas = int32_array(&mut reader)?;
        int32_array(&mut reader)?; // replicas being removed
        int32_array(&mut reader)?; // replicas being added
        let leader = reader.int32()?;
        let leader_epoch = reader.int32()?;

        if let Some(topic) = self.names_by_id.get(&topic_id).and_then(|name| self.topics_by_name.get_mut(name)) {
            topic.partitions.push(Partition { index, leader, leader_epoch, replicas, in_sync_replicas });
        }
        Ok(())
    }
}

fn int32_array(reader: &mut Reader) -> Result<Vec<i32>> {
    (0..reader.compact_array_length()?).map(|_| reader.int32()).collect()
}
