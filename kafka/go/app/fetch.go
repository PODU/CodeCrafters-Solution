package main

import (
	"errors"
	"io/fs"
	"os"
	"path/filepath"
	"strconv"
)

const errUnknownTopicID int16 = 100

type fetchPartition struct {
	index       int32
	fetchOffset int64
}

type fetchTopic struct {
	id         [16]byte
	partitions []fetchPartition
}

// respondFetch answers Fetch (key 1, version 16): what's stored in the partitions a consumer asks for.
func respondFetch(req *request, metadata *clusterMetadata, logDir string) ([]byte, error) {
	topics, err := parseFetchTopics(req.body)
	if err != nil {
		return nil, err
	}

	w := (&wireWriter{}).
		int32(0).       // throttle_time_ms
		int16(errNone). // error_code
		int32(0)        // session_id: we don't do fetch sessions
	w.arrayLength(len(topics))
	for _, ft := range topics {
		t := metadata.topicWithID(ft.id)
		w.uuid(ft.id).arrayLength(len(ft.partitions))
		for _, p := range ft.partitions {
			if err := writeFetchPartition(w, t, p, logDir); err != nil {
				return nil, err
			}
		}
		w.emptyTaggedFields()
	}
	return w.emptyTaggedFields().bytes(), nil
}

func writeFetchPartition(w *wireWriter, t *topic, p fetchPartition, logDir string) error {
	if t == nil {
		w.int32(p.index).
			int16(errUnknownTopicID).
			int64(-1).int64(-1).int64(-1). // high watermark, last stable offset, log start offset
			arrayLength(0).                // no aborted transactions
			int32(-1).                     // preferred read replica
			compactBytes([]byte{}).
			emptyTaggedFields()
		return nil
	}

	// The log on disk already holds whole record batches, in exactly the format
	// the response wants, so they're sent back byte for byte.
	path := filepath.Join(logDir, t.name+"-"+strconv.Itoa(int(p.index)), logFileName)
	batches, err := os.ReadFile(path)
	if errors.Is(err, fs.ErrNotExist) {
		batches, err = []byte{}, nil
	}
	if err != nil {
		return err
	}
	highWatermark := nextOffset(batches)
	w.int32(p.index).
		int16(errNone).
		int64(highWatermark).
		int64(highWatermark). // last stable offset: no transactions here, so the same
		int64(0).             // log start offset
		arrayLength(0).       // no aborted transactions
		int32(-1).            // preferred read replica: none, read from us
		compactBytes(batches).
		emptyTaggedFields()
	return nil
}

func parseFetchTopics(body *wireReader) ([]fetchTopic, error) {
	body.int32() // max_wait_ms
	body.int32() // min_bytes
	body.int32() // max_bytes
	body.int8()  // isolation_level
	body.int32() // session_id
	body.int32() // session_epoch

	var topics []fetchTopic
	topicCount := body.compactArrayLength()
	for t := 0; t < topicCount && body.err == nil; t++ {
		ft := fetchTopic{id: body.uuid()}
		partitionCount := body.compactArrayLength()
		for i := 0; i < partitionCount && body.err == nil; i++ {
			p := fetchPartition{index: body.int32()}
			body.int32() // current_leader_epoch
			p.fetchOffset = body.int64()
			body.int32() // last_fetched_epoch
			body.int64() // log_start_offset
			body.int32() // partition_max_bytes
			body.skipTaggedFields()
			ft.partitions = append(ft.partitions, p)
		}
		body.skipTaggedFields()
		topics = append(topics, ft)
	}
	// Forgotten topics and the rack ID follow. They don't affect what we send back.
	return topics, body.err
}
