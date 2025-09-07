package main

import "sort"

const (
	errNone                    int16 = 0
	errUnknownTopicOrPartition int16 = 3
)

// respondDescribeTopicPartitions answers DescribeTopicPartitions (key 75, version 0):
// the partitions of each topic asked about.
func respondDescribeTopicPartitions(req *request, metadata *clusterMetadata) ([]byte, error) {
	body := req.body
	var names []string
	count := body.compactArrayLength()
	for i := 0; i < count && body.err == nil; i++ {
		names = append(names, body.compactString())
		body.skipTaggedFields()
	}
	if body.err != nil {
		return nil, body.err
	}
	// The rest of the request is a partition limit and a paging cursor. We answer everything in one go.
	sort.Strings(names) // the response lists topics alphabetically

	w := (&wireWriter{}).int32(0) // throttle_time_ms
	w.arrayLength(len(names))
	for _, name := range names {
		writeTopic(w, name, metadata.topicNamed(name))
	}
	return w.int8(-1). // next_cursor: null, since there's no next page
				emptyTaggedFields().
				bytes(), nil
}

func writeTopic(w *wireWriter, name string, t *topic) {
	var id [16]byte // all zeroes for a topic we don't know
	var partitions []partition
	errorCode := errUnknownTopicOrPartition
	if t != nil {
		id, partitions, errorCode = t.id, t.partitions, errNone
	}
	w.int16(errorCode).compactString(name).uuid(id).bool(false) // is_internal
	w.arrayLength(len(partitions))
	for _, p := range partitions {
		w.int16(errNone).
			int32(p.index).
			int32(p.leader).
			int32(p.leaderEpoch).
			compactInt32Array(p.replicas).
			compactInt32Array(p.inSyncReplicas).
			compactInt32Array(nil). // eligible leader replicas
			compactInt32Array(nil). // last known eligible leader replicas
			compactInt32Array(nil). // offline replicas
			emptyTaggedFields()
	}
	w.int32(0). // topic_authorized_operations
			emptyTaggedFields()
}
