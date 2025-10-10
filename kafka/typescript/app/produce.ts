// Produce (key 0, version 11): appends the record batches a producer sends to the partitions' logs.
import fs from "node:fs";
import path from "node:path";
import { WireReader, WireWriter } from "./wire.ts";
import type { Request } from "./request.ts";
import { isFile, partitionOf, type ClusterMetadata, type Topic } from "./cluster_metadata.ts";
import { nextOffset, withBaseOffset } from "./record_batches.ts";

const NO_ERROR = 0;
const UNKNOWN_TOPIC_OR_PARTITION = 3;

interface PartitionData {
  index: number;
  records: Buffer | null;
}

interface TopicData {
  name: string;
  partitions: PartitionData[];
}

export function respond(request: Request, metadata: ClusterMetadata, logDirectory: string): Buffer {
  const body = request.body;
  body.compactString(); // transactional_id
  body.int16(); // acks
  body.int32(); // timeout_ms
  const topics = parseTopics(body);

  const response = new WireWriter();
  response.compactArray(topics, (topic) => {
    response.compactString(topic.name);
    response.compactArray(topic.partitions, (partition) =>
      writePartitionResult(response, metadata.topicNamed(topic.name), topic.name, partition, logDirectory),
    );
    response.emptyTaggedFields();
  });
  return response
    .int32(0) // throttle_time_ms
    .emptyTaggedFields()
    .toBuffer();
}

function writePartitionResult(
  response: WireWriter,
  topic: Topic | null,
  topicName: string,
  partition: PartitionData,
  logDirectory: string,
): void {
  const exists = topic !== null && partitionOf(topic, partition.index) !== null;
  if (!exists) {
    response
      .int32(partition.index)
      .int16(UNKNOWN_TOPIC_OR_PARTITION)
      .int64(-1) // base_offset
      .int64(-1) // log_append_time_ms
      .int64(-1); // log_start_offset
  } else {
    const baseOffset = append(logDirectory, topicName, partition);
    response
      .int32(partition.index)
      .int16(NO_ERROR)
      .int64(baseOffset)
      .int64(-1) // log_append_time_ms: -1 means the producer's own timestamps were kept
      .int64(0); // log_start_offset: we never delete old records
  }
  response
    .unsignedVarint(1) // no per-record errors
    .compactString(null) // error_message
    .emptyTaggedFields();
}

/**
 * Appends the batches to the partition's log, numbered to follow on from
 * what's already there, and returns the offset of the first new record.
 * It is synchronous, so on the single JavaScript thread no two appends can interleave.
 */
function append(logDirectory: string, topicName: string, partition: PartitionData): bigint {
  const directory = path.join(logDirectory, `${topicName}-${partition.index}`);
  const log = path.join(directory, "00000000000000000000.log");
  fs.mkdirSync(directory, { recursive: true });
  const baseOffset = isFile(log) ? nextOffset(fs.readFileSync(log)) : 0n;
  if (partition.records !== null) {
    fs.appendFileSync(log, withBaseOffset(partition.records, baseOffset));
  }
  return baseOffset;
}

function parseTopics(body: WireReader): TopicData[] {
  const topics: TopicData[] = [];
  const topicCount = body.compactArrayLength();
  for (let t = 0; t < topicCount; t++) {
    const name = body.compactString() ?? "";
    const partitions: PartitionData[] = [];
    const partitionCount = body.compactArrayLength();
    for (let p = 0; p < partitionCount; p++) {
      const index = body.int32();
      const records = body.compactBytes();
      body.skipTaggedFields();
      partitions.push({ index, records });
    }
    body.skipTaggedFields();
    topics.push({ name, partitions });
  }
  return topics;
}
