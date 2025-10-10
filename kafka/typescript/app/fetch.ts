// Fetch (key 1, version 16): hands back what's stored in the partitions a consumer asks for.
import fs from "node:fs";
import path from "node:path";
import { WireReader, WireWriter } from "./wire.ts";
import type { Request } from "./request.ts";
import { isFile, type ClusterMetadata, type Topic } from "./cluster_metadata.ts";
import { nextOffset } from "./record_batches.ts";

const NO_ERROR = 0;
const UNKNOWN_TOPIC_ID = 100;

interface PartitionRequest {
  index: number;
  fetchOffset: bigint;
}

interface TopicRequest {
  topicId: Buffer;
  partitions: PartitionRequest[];
}

export function respond(request: Request, metadata: ClusterMetadata, logDirectory: string): Buffer {
  const topics = parseTopics(request.body);

  const response = new WireWriter()
    .int32(0) // throttle_time_ms
    .int16(NO_ERROR)
    .int32(0); // session_id: we don't do fetch sessions
  response.compactArray(topics, (topicRequest) => {
    const topic = metadata.topicWithId(topicRequest.topicId);
    response.uuid(topicRequest.topicId);
    response.compactArray(topicRequest.partitions, (partition) =>
      writePartition(response, topic, partition, logDirectory),
    );
    response.emptyTaggedFields();
  });
  return response.emptyTaggedFields().toBuffer();
}

function writePartition(
  response: WireWriter,
  topic: Topic | null,
  partition: PartitionRequest,
  logDirectory: string,
): void {
  if (topic === null) {
    response
      .int32(partition.index)
      .int16(UNKNOWN_TOPIC_ID)
      .int64(-1) // high watermark
      .int64(-1) // last stable offset
      .int64(-1) // log start offset
      .unsignedVarint(1) // no aborted transactions
      .int32(-1) // preferred read replica
      .compactBytes(Buffer.alloc(0))
      .emptyTaggedFields();
    return;
  }

  // The log on disk already holds whole record batches, in exactly the format
  // the response wants, so they're sent back byte for byte.
  const log = path.join(logDirectory, `${topic.name}-${partition.index}`, "00000000000000000000.log");
  const records = isFile(log) ? fs.readFileSync(log) : Buffer.alloc(0);
  const highWatermark = nextOffset(records);
  response
    .int32(partition.index)
    .int16(NO_ERROR)
    .int64(highWatermark)
    .int64(highWatermark) // last stable offset: no transactions here, so the same
    .int64(0) // log start offset
    .unsignedVarint(1) // no aborted transactions
    .int32(-1) // preferred read replica: none, read from us
    .compactBytes(records)
    .emptyTaggedFields();
}

function parseTopics(body: WireReader): TopicRequest[] {
  body.int32(); // max_wait_ms
  body.int32(); // min_bytes
  body.int32(); // max_bytes
  body.int8(); // isolation_level
  body.int32(); // session_id
  body.int32(); // session_epoch

  const topics: TopicRequest[] = [];
  const topicCount = body.compactArrayLength();
  for (let t = 0; t < topicCount; t++) {
    const topicId = Buffer.from(body.uuid());
    const partitions: PartitionRequest[] = [];
    const partitionCount = body.compactArrayLength();
    for (let p = 0; p < partitionCount; p++) {
      const index = body.int32();
      body.int32(); // current_leader_epoch
      const fetchOffset = body.int64();
      body.int32(); // last_fetched_epoch
      body.int64(); // log_start_offset
      body.int32(); // partition_max_bytes
      body.skipTaggedFields();
      partitions.push({ index, fetchOffset });
    }
    body.skipTaggedFields();
    topics.push({ topicId, partitions });
  }
  // Forgotten topics and the rack ID follow. They don't affect what we send back.
  return topics;
}
