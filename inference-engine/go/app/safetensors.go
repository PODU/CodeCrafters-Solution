package main

import (
	"encoding/binary"
	"encoding/json"
	"fmt"
	"io"
	"math"
	"os"
	"unsafe"
)

type tensor struct {
	DType  string
	Shape  []int
	Values []float32
}

func loadTensors(path string) (map[string]tensor, error) {
	f, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer f.Close()

	var headerLen uint64
	if err := binary.Read(f, binary.LittleEndian, &headerLen); err != nil {
		return nil, err
	}
	headerBytes := make([]byte, headerLen)
	if _, err := io.ReadFull(f, headerBytes); err != nil {
		return nil, err
	}
	var header map[string]json.RawMessage
	if err := json.Unmarshal(headerBytes, &header); err != nil {
		return nil, err
	}
	// Read the data section into one exactly-sized buffer (io.ReadAll would
	// grow and copy it), so GPT-2's weights take ~548 MB rather than twice that.
	stat, err := f.Stat()
	if err != nil {
		return nil, err
	}
	data := make([]byte, stat.Size()-8-int64(headerLen))
	if _, err := io.ReadFull(f, data); err != nil {
		return nil, err
	}

	tensors := make(map[string]tensor, len(header))
	for name, rawInfo := range header {
		if name == "__metadata__" {
			continue
		}
		var info struct {
			DType       string `json:"dtype"`
			Shape       []int  `json:"shape"`
			DataOffsets [2]int `json:"data_offsets"`
		}
		if err := json.Unmarshal(rawInfo, &info); err != nil {
			return nil, fmt.Errorf("tensor %s: %w", name, err)
		}
		if info.Shape == nil {
			info.Shape = []int{}
		}
		raw := data[info.DataOffsets[0]:info.DataOffsets[1]]
		var values []float32
		switch info.DType {
		case "F32":
			values = float32View(raw)
		case "I32":
			values = make([]float32, len(raw)/4)
			for i := range values {
				values[i] = float32(int32(binary.LittleEndian.Uint32(raw[i*4:])))
			}
		default:
			return nil, fmt.Errorf("unsupported dtype %s", info.DType)
		}
		tensors[name] = tensor{DType: info.DType, Shape: info.Shape, Values: values}
	}
	return tensors, nil
}

// float32View aliases the bytes as []float32 when the host is little-endian and
// the buffer is 4-aligned; otherwise it decodes a copy.
func float32View(raw []byte) []float32 {
	n := len(raw) / 4
	if n == 0 {
		return []float32{}
	}
	if littleEndian && uintptr(unsafe.Pointer(&raw[0]))%4 == 0 {
		return unsafe.Slice((*float32)(unsafe.Pointer(&raw[0])), n)
	}
	values := make([]float32, n)
	for i := range values {
		values[i] = math.Float32frombits(binary.LittleEndian.Uint32(raw[i*4:]))
	}
	return values
}

var littleEndian = func() bool {
	x := uint16(1)
	return *(*byte)(unsafe.Pointer(&x)) == 1
}()
