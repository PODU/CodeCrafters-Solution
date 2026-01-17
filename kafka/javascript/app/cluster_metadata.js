// What the cluster knows about its topics, read from the __cluster_metadata log.
// That log is a series of record batches, and each record's value is one
// metadata change: a topic was created, a partition was assigned, and so on.
// The schemas live in Kafka's source, under metadata/src/main/resources/common/metadata.
import fs from "node:fs";
import path from "node:path";
import { WireReader } from "./wire.js";
import { records } from "./record_batches.js";

const TOPIC_RECORD = 2;
const PARTITION_RECORD = 3;

export class ClusterMetadata {
  #topicsByName = new Map();
  #topicsById = new Map();

  /** A missing log just means a cluster with no topics yet. */
  static load(logDirectory) {
    const metadata = new ClusterMetadata();
    const log = path.join(logDirectory, "__cluster_metadata-0", "00000000000000000000.log");
    if (isFile(log)) {
      metadata.#read(fs.readFileSync(log));
    }
    return metadata;
  }

  topicNamed(name) {
    return this.#topicsByName.get(name) ?? null;
  }

  topicWithId(id) {
    return this.#topicsById.get(Buffer.from(id).toString("hex")) ?? null;
  }

  #read(log) {
    const partitionRecords = [];
    for (const record of records(log)) {
      if (record.value === null || record.value.length < 3) continue;
      const value = new WireReader(record.value);
      value.int8(); // frame version
      const type = value.int8();
      value.int8(); // record version
      if (type === TOPIC_RECORD) {
        const name = value.compactString();
        const topic = { name, id: Buffer.from(value.uuid()), partitions: [] };
        this.#topicsByName.set(name, topic);
        this.#topicsById.set(topic.id.toString("hex"), topic);
      } else if (type === PARTITION_RECORD) {
        partitionRecords.push(record.value);
      }
    }
    // Partitions name their topic by ID, so they're matched up once every topic is known.
    for (const value of partitionRecords) this.#addPartition(value);
    for (const topic of this.#topicsByName.values()) {
      topic.partitions.sort((a, b) => a.index - b.index);
    }
  }

  #addPartition(value) {
    const reader = new WireReader(value);
    reader.int8(); // frame version
    reader.int8(); // type
    reader.int8(); // record version
    const index = reader.int32();
    const topicId = reader.uuid();
    const replicas = int32Array(reader);
    const inSyncReplicas = int32Array(reader);
    int32Array(reader); // replicas being removed
    int32Array(reader); // replicas being added
    const leader = reader.int32();
    const leaderEpoch = reader.int32();

    const topic = this.topicWithId(topicId);
    if (topic !== null) {
      topic.partitions.push({ index, leader, leaderEpoch, replicas, inSyncReplicas });
    }
  }
}

export function partitionOf(topic, index) {
  return topic.partitions.find((partition) => partition.index === index) ?? null;
}

export function isFile(file) {
  try {
    return fs.statSync(file).isFile();
  } catch {
    return false;
  }
}

function int32Array(reader) {
  const count = reader.compactArrayLength();
  const values = [];
  for (let i = 0; i < count; i++) values.push(reader.int32());
  return values;
}
