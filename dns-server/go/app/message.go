package main

import (
	"bytes"
	"encoding/binary"
	"errors"
	"strings"
)

const (
	typeA   = 1
	classIn = 1
)

// message is a DNS message: a 12-byte header, then the question, answer, authority and
// additional sections. The wire format is in RFC 1035, section 4.1.
type message struct {
	header      header
	questions   []question
	answers     []resourceRecord
	authorities []resourceRecord
	additionals []resourceRecord
}

// header holds only the flags. The section counts come from the slices when the message is written.
type header struct {
	id                 uint16
	response           bool
	opcode             int
	authoritative      bool
	truncated          bool
	recursionDesired   bool
	recursionAvailable bool
	responseCode       int
}

// Names are kept as Go strings of the raw label bytes, so any byte survives the trip
// from parsing to writing unchanged, and non-ASCII names aren't reinterpreted as UTF-8.
type question struct {
	name  string
	qtype uint16
	class uint16
}

// resourceRecord keeps data as raw bytes: for an A record, the four bytes of the address.
type resourceRecord struct {
	name  string
	rtype uint16
	class uint16
	ttl   uint32
	data  []byte
}

// parseMessage reads a whole message, or returns an error if it's cut short or malformed.
func parseMessage(packet []byte) (*message, error) {
	in := &reader{packet: packet}
	id := in.u16()
	flags := in.u16()
	h := header{
		id:                 id,
		response:           flags&0x8000 != 0,
		opcode:             int(flags>>11) & 0xF,
		authoritative:      flags&0x0400 != 0,
		truncated:          flags&0x0200 != 0,
		recursionDesired:   flags&0x0100 != 0,
		recursionAvailable: flags&0x0080 != 0,
		responseCode:       int(flags & 0xF),
	}
	questionCount := in.u16()
	answerCount := in.u16()
	authorityCount := in.u16()
	additionalCount := in.u16()

	var questions []question
	for i := 0; i < int(questionCount) && in.err == nil; i++ {
		name := in.name()
		questions = append(questions, question{name, in.u16(), in.u16()})
	}
	m := &message{
		header:      h,
		questions:   questions,
		answers:     in.records(answerCount),
		authorities: in.records(authorityCount),
		additionals: in.records(additionalCount),
	}
	if in.err != nil {
		return nil, in.err
	}
	return m, nil
}

// reader walks through a packet. The first problem it hits is kept in err, and every
// read after that returns zero values, so callers only need to check err at the end.
type reader struct {
	packet   []byte
	position int
	err      error
}

func (r *reader) fail(message string) {
	if r.err == nil {
		r.err = errors.New(message)
	}
}

func (r *reader) u16() uint16 {
	if r.err != nil {
		return 0
	}
	if r.position+2 > len(r.packet) {
		r.fail("message ends early")
		return 0
	}
	value := binary.BigEndian.Uint16(r.packet[r.position:])
	r.position += 2
	return value
}

func (r *reader) u32() uint32 {
	return uint32(r.u16())<<16 | uint32(r.u16())
}

func (r *reader) records(count uint16) []resourceRecord {
	var records []resourceRecord
	for i := 0; i < int(count) && r.err == nil; i++ {
		name := r.name()
		rtype := r.u16()
		class := r.u16()
		ttl := r.u32()
		dataLength := int(r.u16())
		if r.err != nil {
			break
		}
		if r.position+dataLength > len(r.packet) {
			r.fail("record data runs past the end of the message")
			break
		}
		data := bytes.Clone(r.packet[r.position : r.position+dataLength])
		r.position += dataLength
		records = append(records, resourceRecord{name, rtype, class, ttl, data})
	}
	return records
}

// name reads a name: a run of labels, each a length byte and that many characters,
// ending with a zero length. To save space, a name can instead end with a pointer:
// two bytes starting with binary 11, whose other 14 bits give the offset of the
// rest of the name earlier in the message.
func (r *reader) name() string {
	if r.err != nil {
		return ""
	}
	var name strings.Builder
	cursor := r.position
	jumped := false
	jumps := 0
	for {
		if cursor >= len(r.packet) {
			r.fail("name runs past the end of the message")
			return ""
		}
		labelLength := int(r.packet[cursor])
		if labelLength&0xC0 == 0xC0 {
			if cursor+1 >= len(r.packet) {
				r.fail("name runs past the end of the message")
				return ""
			}
			jumps++
			if jumps > 64 {
				r.fail("compression pointers go round in a loop")
				return ""
			}
			target := (labelLength&0x3F)<<8 | int(r.packet[cursor+1])
			if !jumped {
				r.position = cursor + 2 // reading carries on after the pointer, not after where it points
				jumped = true
			}
			cursor = target
			continue
		}
		if labelLength == 0 {
			if !jumped {
				r.position = cursor + 1
			}
			return name.String()
		}
		if cursor+1+labelLength > len(r.packet) {
			r.fail("label runs past the end of the message")
			return ""
		}
		if name.Len() > 0 {
			name.WriteByte('.')
		}
		name.Write(r.packet[cursor+1 : cursor+1+labelLength])
		cursor += 1 + labelLength
	}
}

// toBytes writes the message out without compressing names. The tester doesn't need it,
// and the answers stay small. It fails only if a name has an empty or over-long label.
func (m *message) toBytes() ([]byte, error) {
	out := make([]byte, 0, 512)
	h := m.header
	var flags uint16
	if h.response {
		flags |= 0x8000
	}
	flags |= uint16(h.opcode&0xF) << 11
	if h.authoritative {
		flags |= 0x0400
	}
	if h.truncated {
		flags |= 0x0200
	}
	if h.recursionDesired {
		flags |= 0x0100
	}
	if h.recursionAvailable {
		flags |= 0x0080
	}
	flags |= uint16(h.responseCode & 0xF)

	out = binary.BigEndian.AppendUint16(out, h.id)
	out = binary.BigEndian.AppendUint16(out, flags)
	out = binary.BigEndian.AppendUint16(out, uint16(len(m.questions)))
	out = binary.BigEndian.AppendUint16(out, uint16(len(m.answers)))
	out = binary.BigEndian.AppendUint16(out, uint16(len(m.authorities)))
	out = binary.BigEndian.AppendUint16(out, uint16(len(m.additionals)))

	var err error
	for _, q := range m.questions {
		if out, err = appendName(out, q.name); err != nil {
			return nil, err
		}
		out = binary.BigEndian.AppendUint16(out, q.qtype)
		out = binary.BigEndian.AppendUint16(out, q.class)
	}
	for _, section := range [][]resourceRecord{m.answers, m.authorities, m.additionals} {
		for _, record := range section {
			if out, err = appendName(out, record.name); err != nil {
				return nil, err
			}
			out = binary.BigEndian.AppendUint16(out, record.rtype)
			out = binary.BigEndian.AppendUint16(out, record.class)
			out = binary.BigEndian.AppendUint32(out, record.ttl)
			out = binary.BigEndian.AppendUint16(out, uint16(len(record.data)))
			out = append(out, record.data...)
		}
	}
	return out, nil
}

func appendName(out []byte, name string) ([]byte, error) {
	if name != "" {
		for _, label := range splitLabels(name) {
			if len(label) == 0 || len(label) > 63 {
				return nil, errors.New("bad label in " + name)
			}
			out = append(out, byte(len(label)))
			out = append(out, label...)
		}
	}
	return append(out, 0), nil // the root: an empty label ends every name
}

// splitLabels splits a name at its dots, dropping any empty labels at the end, the way
// the Java solution's String.split does. So "a." is written as just "a".
func splitLabels(name string) []string {
	labels := strings.Split(name, ".")
	for len(labels) > 0 && labels[len(labels)-1] == "" {
		labels = labels[:len(labels)-1]
	}
	return labels
}
