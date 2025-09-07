package main

import "encoding/binary"

// Kafka's on-disk and on-the-wire RecordBatch format (magic version 2).
// A log file is just batches one after another, each starting with:
//
//	baseOffset int64, batchLength int32, partitionLeaderEpoch int32, magic int8,
//	crc int32, attributes int16, lastOffsetDelta int32, baseTimestamp int64,
//	maxTimestamp int64, producerId int64, producerEpoch int16, baseSequence int32,
//	recordCount int32, then the records.
//
// batchLength counts everything after itself, so a batch is batchLength + 12 bytes long.
const (
	baseOffsetAndLength     = 12
	lastOffsetDeltaPosition = 23
	recordCountPosition     = 57
	recordsPosition         = 61
)

type logRecord struct {
	key   []byte
	value []byte
}

// eachBatch calls fn with the start and end of every complete batch in a log.
// A half-written batch at the end of the file is ignored.
func eachBatch(log []byte, fn func(start, end int)) {
	for pos := 0; pos+baseOffsetAndLength <= len(log); {
		length := int(int32(binary.BigEndian.Uint32(log[pos+8:])))
		end := pos + baseOffsetAndLength + length
		if end > len(log) || end < pos+recordsPosition {
			return
		}
		fn(pos, end)
		pos = end
	}
}

func records(log []byte) []logRecord {
	var out []logRecord
	eachBatch(log, func(start, end int) {
		count := int(int32(binary.BigEndian.Uint32(log[start+recordCountPosition:])))
		r := newWireReader(log[start+recordsPosition : end])
		for i := 0; i < count; i++ {
			rec, ok := readRecord(r)
			if !ok {
				return
			}
			out = append(out, rec)
		}
	})
	return out
}

// readRecord reads a record: length, attributes, timestamp and offset deltas,
// key, value and headers, mostly as varints.
func readRecord(r *wireReader) (logRecord, bool) {
	length := int(r.varint())
	end := r.pos + length
	r.int8()   // attributes
	r.varint() // timestamp delta
	r.varint() // offset delta
	var rec logRecord
	if n := int(r.varint()); n >= 0 {
		rec.key = r.bytes(n)
	}
	if n := int(r.varint()); n >= 0 {
		rec.value = r.bytes(n)
	}
	if r.err != nil || end > len(r.data) {
		return logRecord{}, false
	}
	r.pos = end // skip the headers, which we don't need
	return rec, true
}

// nextOffset is the offset the next appended record will get: one past the last record in the log.
func nextOffset(log []byte) int64 {
	var next int64
	eachBatch(log, func(start, _ int) {
		base := int64(binary.BigEndian.Uint64(log[start:]))
		lastDelta := int64(int32(binary.BigEndian.Uint32(log[start+lastOffsetDeltaPosition:])))
		next = base + lastDelta + 1
	})
	return next
}

// withBaseOffset copies the batches with their base offsets moved to start at first.
// The CRC only covers bytes from the attributes onwards, so it stays valid.
func withBaseOffset(batches []byte, first int64) []byte {
	out := append([]byte{}, batches...)
	offset := first
	eachBatch(out, func(start, _ int) {
		binary.BigEndian.PutUint64(out[start:], uint64(offset))
		offset += int64(int32(binary.BigEndian.Uint32(out[start+lastOffsetDeltaPosition:]))) + 1
	})
	return out
}
