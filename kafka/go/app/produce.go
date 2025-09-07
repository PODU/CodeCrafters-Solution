package main

import (
	"errors"
	"io/fs"
	"os"
	"path/filepath"
	"strconv"
	"sync"
)

type producePartition struct {
	index   int32
	records []byte
}

type produceTopic struct {
	name       string
	partitions []producePartition
}

// appendMu serialises appends, so concurrent producers never hand out the same offset.
var appendMu sync.Mutex

// respondProduce answers Produce (key 0, version 11): it appends the record
// batches a producer sends to the partitions' logs.
func respondProduce(req *request, metadata *clusterMetadata, logDir string) ([]byte, error) {
	body := req.body
	body.compactString() // transactional_id
	body.int16()         // acks
	body.int32()         // timeout_ms
	topics, err := parseProduceTopics(body)
	if err != nil {
		return nil, err
	}

	w := (&wireWriter{}).arrayLength(len(topics))
	for _, pt := range topics {
		w.compactString(pt.name).arrayLength(len(pt.partitions))
		t := metadata.topicNamed(pt.name)
		for _, p := range pt.partitions {
			if err := writePartitionResult(w, t, pt.name, p, logDir); err != nil {
				return nil, err
			}
		}
		w.emptyTaggedFields()
	}
	return w.int32(0). // throttle_time_ms
				emptyTaggedFields().
				bytes(), nil
}

func writePartitionResult(w *wireWriter, t *topic, topicName string, p producePartition, logDir string) error {
	if t == nil || t.partition(p.index) == nil {
		w.int32(p.index).
			int16(errUnknownTopicOrPartition).
			int64(-1). // base_offset
			int64(-1). // log_append_time_ms
			int64(-1)  // log_start_offset
	} else {
		baseOffset, err := appendBatches(logDir, topicName, p)
		if err != nil {
			return err
		}
		w.int32(p.index).
			int16(errNone).
			int64(baseOffset).
			int64(-1). // log_append_time_ms: -1 means the producer's own timestamps were kept
			int64(0)   // log_start_offset: we never delete old records
	}
	w.arrayLength(0). // no per-record errors
				nullCompactString(). // error_message
				emptyTaggedFields()
	return nil
}

// appendBatches appends the batches to the partition's log, numbered to follow
// on from what's already there, and returns the offset of the first new record.
func appendBatches(logDir, topicName string, p producePartition) (int64, error) {
	appendMu.Lock()
	defer appendMu.Unlock()

	dir := filepath.Join(logDir, topicName+"-"+strconv.Itoa(int(p.index)))
	path := filepath.Join(dir, logFileName)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return 0, err
	}
	existing, err := os.ReadFile(path)
	if err != nil && !errors.Is(err, fs.ErrNotExist) {
		return 0, err
	}
	baseOffset := nextOffset(existing)
	if p.records == nil {
		return baseOffset, nil
	}
	f, err := os.OpenFile(path, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o644)
	if err != nil {
		return 0, err
	}
	if _, err := f.Write(withBaseOffset(p.records, baseOffset)); err != nil {
		f.Close()
		return 0, err
	}
	return baseOffset, f.Close()
}

func parseProduceTopics(body *wireReader) ([]produceTopic, error) {
	var topics []produceTopic
	topicCount := body.compactArrayLength()
	for t := 0; t < topicCount && body.err == nil; t++ {
		pt := produceTopic{name: body.compactString()}
		partitionCount := body.compactArrayLength()
		for i := 0; i < partitionCount && body.err == nil; i++ {
			p := producePartition{index: body.int32(), records: body.compactBytes()}
			body.skipTaggedFields()
			pt.partitions = append(pt.partitions, p)
		}
		body.skipTaggedFields()
		topics = append(topics, pt)
	}
	return topics, body.err
}
