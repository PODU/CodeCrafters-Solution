package main

import (
	"errors"
	"io/fs"
	"os"
	"path/filepath"
	"sort"
)

// Record types in the __cluster_metadata log. The schemas live in Kafka's
// source, under metadata/src/main/resources/common/metadata.
const (
	topicRecordType     = 2
	partitionRecordType = 3
)

type partition struct {
	index          int32
	leader         int32
	leaderEpoch    int32
	replicas       []int32
	inSyncReplicas []int32
}

type topic struct {
	name       string
	id         [16]byte
	partitions []partition
}

func (t *topic) partition(index int32) *partition {
	for i := range t.partitions {
		if t.partitions[i].index == index {
			return &t.partitions[i]
		}
	}
	return nil
}

// clusterMetadata is what the cluster knows about its topics, read from the
// __cluster_metadata log. That log is a series of record batches, and each
// record's value is one metadata change: a topic was created, a partition was
// assigned, and so on.
type clusterMetadata struct {
	byName map[string]*topic
	byID   map[[16]byte]*topic
}

// A missing log just means a cluster with no topics yet.
func loadClusterMetadata(logDir string) (*clusterMetadata, error) {
	m := &clusterMetadata{byName: map[string]*topic{}, byID: map[[16]byte]*topic{}}
	data, err := os.ReadFile(filepath.Join(logDir, "__cluster_metadata-0", logFileName))
	if errors.Is(err, fs.ErrNotExist) {
		return m, nil
	}
	if err != nil {
		return nil, err
	}
	m.read(data)
	return m, nil
}

func (m *clusterMetadata) topicNamed(name string) *topic {
	return m.byName[name]
}

func (m *clusterMetadata) topicWithID(id [16]byte) *topic {
	return m.byID[id]
}

func (m *clusterMetadata) read(log []byte) {
	var partitionValues [][]byte
	for _, rec := range records(log) {
		if len(rec.value) < 3 {
			continue
		}
		r := newWireReader(rec.value)
		r.int8() // frame version
		recordType := r.int8()
		r.int8() // record version
		switch recordType {
		case topicRecordType:
			t := &topic{name: r.compactString(), id: r.uuid()}
			if r.err == nil {
				m.byName[t.name] = t
				m.byID[t.id] = t
			}
		case partitionRecordType:
			partitionValues = append(partitionValues, rec.value)
		}
	}
	// Partitions name their topic by ID, so they're matched up once every topic is known.
	for _, value := range partitionValues {
		m.addPartition(value)
	}
	for _, t := range m.byName {
		sort.Slice(t.partitions, func(i, j int) bool { return t.partitions[i].index < t.partitions[j].index })
	}
}

func (m *clusterMetadata) addPartition(value []byte) {
	r := newWireReader(value)
	r.int8() // frame version
	r.int8() // type
	r.int8() // record version
	p := partition{index: r.int32()}
	topicID := r.uuid()
	p.replicas = int32Array(r)
	p.inSyncReplicas = int32Array(r)
	int32Array(r) // replicas being removed
	int32Array(r) // replicas being added
	p.leader = r.int32()
	p.leaderEpoch = r.int32()
	if r.err != nil {
		return
	}
	if t := m.topicWithID(topicID); t != nil {
		t.partitions = append(t.partitions, p)
	}
}

func int32Array(r *wireReader) []int32 {
	n := r.compactArrayLength()
	values := []int32{}
	for i := 0; i < n && r.err == nil; i++ {
		values = append(values, r.int32())
	}
	return values
}
