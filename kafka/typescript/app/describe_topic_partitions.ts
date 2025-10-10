// DescribeTopicPartitions (key 75, version 0): the partitions of each topic asked about.
import { WireWriter } from "./wire.ts";
import type { Request } from "./request.ts";
import type { ClusterMetadata, Topic } from "./cluster_metadata.ts";

const NO_ERROR = 0;
const UNKNOWN_TOPIC_OR_PARTITION = 3;
const NO_TOPIC_ID = Buffer.alloc(16);

export function respond(request: Request, metadata: ClusterMetadata): Buffer {
  const body = request.body;
  const names: string[] = [];
  const count = body.compactArrayLength();
  for (let i = 0; i < count; i++) {
    names.push(body.compactString() ?? "");
    body.skipTaggedFields();
  }
  // The rest of the request is a partition limit and a paging cursor. We answer everything in one go.
  names.sort(); // the response lists topics alphabetically

  const response = new WireWriter().int32(0); // throttle_time_ms
  response.compactArray(names, (name) => writeTopic(response, name, metadata.topicNamed(name)));
  return response
    .int8(-1) // next_cursor: null, since there's no next page
    .emptyTaggedFields()
    .toBuffer();
}

function writeTopic(response: WireWriter, name: string, topic: Topic | null): void {
  response
    .int16(topic === null ? UNKNOWN_TOPIC_OR_PARTITION : NO_ERROR)
    .compactString(name)
    .uuid(topic === null ? NO_TOPIC_ID : topic.id)
    .bool(false); // is_internal
  const partitions = topic === null ? [] : topic.partitions;
  response.compactArray(partitions, (partition) => {
    response
      .int16(NO_ERROR)
      .int32(partition.index)
      .int32(partition.leader)
      .int32(partition.leaderEpoch)
      .compactInt32Array(partition.replicas)
      .compactInt32Array(partition.inSyncReplicas)
      .compactInt32Array([]) // eligible leader replicas
      .compactInt32Array([]) // last known eligible leader replicas
      .compactInt32Array([]) // offline replicas
      .emptyTaggedFields();
  });
  response
    .int32(0) // topic_authorized_operations
    .emptyTaggedFields();
}
