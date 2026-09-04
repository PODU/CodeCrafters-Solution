package main

import (
	"bytes"
	"encoding/json"
	"io"
	"math"
	"strconv"
	"strings"
)

// object is a JSON object that keeps its keys in the order they were added, so
// requests are serialized the way they were built (tool schemas in particular).
type object []member

type member struct {
	key   string
	value any
}

func (o object) MarshalJSON() ([]byte, error) {
	var b bytes.Buffer
	b.WriteByte('{')
	for i, m := range o {
		if i > 0 {
			b.WriteByte(',')
		}
		key, err := encodeJSON(m.key)
		if err != nil {
			return nil, err
		}
		value, err := encodeJSON(m.value)
		if err != nil {
			return nil, err
		}
		b.Write(key)
		b.WriteByte(':')
		b.Write(value)
	}
	b.WriteByte('}')
	return b.Bytes(), nil
}

// encodeJSON serializes v compactly, without escaping <, > and &.
func encodeJSON(v any) ([]byte, error) {
	var b bytes.Buffer
	encoder := json.NewEncoder(&b)
	encoder.SetEscapeHTML(false)
	if err := encoder.Encode(v); err != nil {
		return nil, err
	}
	return bytes.TrimSuffix(b.Bytes(), []byte("\n")), nil
}

// The helpers below read untyped JSON the way the Java version reads Jackson
// trees. A nil json.RawMessage stands for a missing value.

// readTree parses the first JSON value in text. Empty text is a missing value, not an error.
func readTree(text string) (json.RawMessage, error) {
	var raw json.RawMessage
	err := json.NewDecoder(strings.NewReader(text)).Decode(&raw)
	if err == io.EOF {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	return raw, nil
}

// kind is the first byte of a value: '{', '[', '"', 'n', 't', 'f', a number's first byte, or 0 if missing.
func kind(raw json.RawMessage) byte {
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 {
		return 0
	}
	return trimmed[0]
}

// members returns an object's fields, or nil when raw isn't an object.
func members(raw json.RawMessage) map[string]json.RawMessage {
	if kind(raw) != '{' {
		return nil
	}
	var fields map[string]json.RawMessage
	if json.Unmarshal(raw, &fields) != nil {
		return nil
	}
	return fields
}

// elements returns an array's items, or nil when raw isn't an array.
func elements(raw json.RawMessage) []json.RawMessage {
	if kind(raw) != '[' {
		return nil
	}
	var items []json.RawMessage
	if json.Unmarshal(raw, &items) != nil {
		return nil
	}
	return items
}

// field is raw.path(key): the field's value, or missing.
func field(raw json.RawMessage, key string) json.RawMessage {
	return members(raw)[key]
}

// asText is Jackson's asText(): a string's value, a scalar's text, "null" for
// null, and "" for objects, arrays and missing values.
func asText(raw json.RawMessage) string {
	switch kind(raw) {
	case 0, '{', '[':
		return ""
	case 'n':
		return "null"
	case '"':
		var s string
		if json.Unmarshal(raw, &s) != nil {
			return ""
		}
		return s
	default:
		return string(bytes.TrimSpace(raw))
	}
}

// asTextOr is Jackson's asText(defaultValue): the default for null or missing values.
func asTextOr(raw json.RawMessage, defaultValue string) string {
	switch kind(raw) {
	case 0, 'n':
		return defaultValue
	}
	return asText(raw)
}

// asInt is Jackson's asInt(defaultValue): numbers are truncated, numeric strings
// parsed, booleans are 1 or 0, and anything else is the default.
func asInt(raw json.RawMessage, defaultValue int) int {
	switch k := kind(raw); {
	case k == 't':
		return 1
	case k == 'f':
		return 0
	case k == '"':
		text := strings.TrimSpace(asText(raw))
		if n, err := strconv.Atoi(text); err == nil {
			return clampInt32(float64(n))
		}
		if f, err := strconv.ParseFloat(text, 64); err == nil {
			return clampInt32(f)
		}
		return defaultValue
	case k == '-' || (k >= '0' && k <= '9'):
		if f, err := strconv.ParseFloat(string(bytes.TrimSpace(raw)), 64); err == nil {
			return clampInt32(f)
		}
		return defaultValue
	default:
		return defaultValue
	}
}

func clampInt32(f float64) int {
	if math.IsNaN(f) {
		return 0
	}
	f = math.Trunc(f)
	if f > math.MaxInt32 {
		return math.MaxInt32
	}
	if f < math.MinInt32 {
		return math.MinInt32
	}
	return int(f)
}

// compactJSON is a value's JSON text, as Jackson's toString() would give it.
func compactJSON(raw json.RawMessage) string {
	var b bytes.Buffer
	if json.Compact(&b, raw) != nil {
		return string(raw)
	}
	return b.String()
}
