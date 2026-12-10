package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"io"
	"mime"
	"net/http"
	"strings"
	"unicode/utf8"

	"golang.org/x/text/cases"
	"golang.org/x/text/unicode/norm"
)

// RequestError is a firewall-generated rejection that happens before any
// detection or forwarding (validation and body-limit failures).
type RequestError struct {
	Status int
	Rule   string
}

func (e *RequestError) Error() string { return e.Rule }

var (
	errInvalid     = &RequestError{http.StatusBadRequest, "invalid_request"}
	errTooLarge    = &RequestError{http.StatusRequestEntityTooLarge, "body_too_large"}
	errUnsupported = &RequestError{http.StatusUnsupportedMediaType, "unsupported_body"}
)

func isHex(c byte) bool {
	return ('0' <= c && c <= '9') || ('a' <= c && c <= 'f') || ('A' <= c && c <= 'F')
}

func unhex(c byte) byte {
	switch {
	case c <= '9':
		return c - '0'
	case c <= 'F':
		return c - 'A' + 10
	default:
		return c - 'a' + 10
	}
}

// percentDecode decodes exactly one layer of %XX escapes. With plus set, '+'
// becomes a space (query and form semantics). Malformed escapes and decoded
// bytes that are not valid UTF-8 are rejected.
func percentDecode(s string, plus bool) (string, error) {
	var out strings.Builder
	out.Grow(len(s))
	for i := 0; i < len(s); i++ {
		c := s[i]
		switch {
		case c == '%':
			if i+2 >= len(s) || !isHex(s[i+1]) || !isHex(s[i+2]) {
				return "", errInvalid
			}
			out.WriteByte(unhex(s[i+1])<<4 | unhex(s[i+2]))
			i += 2
		case c == '+' && plus:
			out.WriteByte(' ')
		default:
			out.WriteByte(c)
		}
	}
	decoded := out.String()
	if !utf8.ValidString(decoded) {
		return "", errInvalid
	}
	return decoded, nil
}

// decodePairs splits an &-separated list into one input per parameter: the
// decoded value of name=value. A bare parameter (no '=') contributes itself
// for queries, but an empty value for form bodies. Names are validated but
// never inspected.
func decodePairs(raw string, bareIsValue bool) ([]string, error) {
	var values []string
	for _, part := range strings.Split(raw, "&") {
		if part == "" {
			continue
		}
		name, value, found := strings.Cut(part, "=")
		if _, err := percentDecode(name, true); err != nil {
			return nil, err
		}
		if !found {
			value = ""
			if bareIsValue {
				value = name
			}
		}
		decoded, err := percentDecode(value, true)
		if err != nil {
			return nil, err
		}
		values = append(values, decoded)
	}
	return values, nil
}

var folder = cases.Fold()

// canonical applies NFKC then full Unicode case folding.
func canonical(s string) string {
	return folder.String(norm.NFKC.String(s))
}

// Target splits the raw request target as received on the wire.
type Target struct {
	Raw, RawPath, RawQuery string
	HasQuery               bool
	Path                   string // percent-decoded once, '+' kept
}

func parseTarget(raw string) (*Target, error) {
	t := &Target{Raw: raw}
	t.RawPath, t.RawQuery, t.HasQuery = strings.Cut(raw, "?")
	path, err := percentDecode(t.RawPath, false)
	if err != nil {
		return nil, err
	}
	t.Path = path
	return t, nil
}

// readBody reads the request body, enforcing the inspection size limit
// without waiting for the bytes beyond it.
func readBody(r *http.Request, policy *Policy) ([]byte, error) {
	if r.Body == nil {
		return nil, nil
	}
	if policy.Inspection == nil {
		return io.ReadAll(r.Body)
	}
	limit := policy.Inspection.MaxBodyBytes
	if r.ContentLength > limit {
		return nil, errTooLarge
	}
	body, err := io.ReadAll(io.LimitReader(r.Body, limit+1))
	if err != nil {
		return nil, errInvalid
	}
	if int64(len(body)) > limit {
		return nil, errTooLarge
	}
	return body, nil
}

func bodyInputs(r *http.Request, body []byte, policy *Policy) ([]string, error) {
	if policy.Inspection == nil {
		return []string{strings.ToValidUTF8(string(body), "�")}, nil
	}
	if len(body) == 0 {
		return nil, nil
	}
	if encoding := strings.TrimSpace(r.Header.Get("Content-Encoding")); encoding != "" && !strings.EqualFold(encoding, "identity") {
		return nil, errUnsupported
	}
	mediaType, _, err := mime.ParseMediaType(r.Header.Get("Content-Type"))
	if err != nil {
		return nil, errUnsupported
	}
	switch mediaType {
	case "application/json":
		if !utf8.Valid(body) {
			return nil, errInvalid
		}
		value, err := parseStrictJSON(body)
		if err != nil {
			return nil, errInvalid
		}
		return value.strings(false), nil
	case "application/x-www-form-urlencoded":
		if !utf8.Valid(body) {
			return nil, errInvalid
		}
		return decodePairs(string(body), false)
	case "text/plain":
		if !utf8.Valid(body) {
			return nil, errInvalid
		}
		return []string{string(body)}, nil
	}
	return nil, errUnsupported
}

// inspectionInputs builds the separate inputs every detector looks at.
func inspectionInputs(r *http.Request, target *Target, body []byte, policy *Policy) ([]string, error) {
	var inputs []string
	if !policy.Normalization {
		inputs = append(inputs, strings.ToValidUTF8(target.Raw, "�"))
	} else {
		inputs = append(inputs, target.Path)
		if target.HasQuery {
			values, err := decodePairs(target.RawQuery, true)
			if err != nil {
				return nil, err
			}
			inputs = append(inputs, values...)
		}
		for _, name := range policy.InspectHeaders {
			for _, value := range r.Header.Values(name) {
				inputs = append(inputs, strings.ToValidUTF8(value, "�"))
			}
		}
	}
	fromBody, err := bodyInputs(r, body, policy)
	if err != nil {
		return nil, err
	}
	inputs = append(inputs, fromBody...)
	if policy.Normalization {
		for i, input := range inputs {
			inputs[i] = canonical(input)
		}
	}
	return inputs, nil
}

// jsonValue is a minimal JSON tree that keeps every object member in order,
// including duplicates, so callers can decide how strict to be.
type jsonValue struct {
	kind    byte // 'o' object, 'a' array, 's' string, 'x' other scalar
	str     string
	keys    []string
	members []*jsonValue // object values (parallel to keys) or array items
	dupKeys bool         // this object or any nested one repeats a key
}

// strings collects decoded strings at every depth; keys are included on
// request when scanning responses.
func (v *jsonValue) strings(withKeys bool) []string {
	var out []string
	var walk func(*jsonValue)
	walk = func(node *jsonValue) {
		switch node.kind {
		case 's':
			out = append(out, node.str)
		case 'o':
			for i, member := range node.members {
				if withKeys {
					out = append(out, node.keys[i])
				}
				walk(member)
			}
		case 'a':
			for _, member := range node.members {
				walk(member)
			}
		}
	}
	walk(v)
	return out
}

var errJSON = errors.New("invalid JSON")

// parseJSON reads exactly one JSON value followed only by whitespace.
func parseJSON(data []byte) (*jsonValue, error) {
	decoder := json.NewDecoder(bytes.NewReader(data))
	decoder.UseNumber()
	value, err := readJSON(decoder)
	if err != nil {
		return nil, err
	}
	if _, err := decoder.Token(); err != io.EOF {
		return nil, errJSON
	}
	return value, nil
}

// parseStrictJSON additionally rejects duplicate keys at any depth.
func parseStrictJSON(data []byte) (*jsonValue, error) {
	value, err := parseJSON(data)
	if err != nil {
		return nil, err
	}
	if value.dupKeys {
		return nil, errJSON
	}
	return value, nil
}

func readJSON(decoder *json.Decoder) (*jsonValue, error) {
	token, err := decoder.Token()
	if err != nil {
		return nil, errJSON
	}
	switch t := token.(type) {
	case json.Delim:
		switch t {
		case '{':
			node := &jsonValue{kind: 'o'}
			seen := map[string]bool{}
			for decoder.More() {
				keyToken, err := decoder.Token()
				if err != nil {
					return nil, errJSON
				}
				key, ok := keyToken.(string)
				if !ok {
					return nil, errJSON
				}
				if seen[key] {
					node.dupKeys = true
				}
				seen[key] = true
				member, err := readJSON(decoder)
				if err != nil {
					return nil, err
				}
				node.dupKeys = node.dupKeys || member.dupKeys
				node.keys = append(node.keys, key)
				node.members = append(node.members, member)
			}
			if end, err := decoder.Token(); err != nil || end != json.Delim('}') {
				return nil, errJSON
			}
			return node, nil
		case '[':
			node := &jsonValue{kind: 'a'}
			for decoder.More() {
				member, err := readJSON(decoder)
				if err != nil {
					return nil, err
				}
				node.dupKeys = node.dupKeys || member.dupKeys
				node.members = append(node.members, member)
			}
			if end, err := decoder.Token(); err != nil || end != json.Delim(']') {
				return nil, errJSON
			}
			return node, nil
		}
		return nil, errJSON
	case string:
		return &jsonValue{kind: 's', str: t}, nil
	default:
		return &jsonValue{kind: 'x'}, nil
	}
}
