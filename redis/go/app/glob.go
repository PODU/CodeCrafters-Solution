package main

import "strings"

// glob is a compiled Redis key pattern: * for anything, ? for one byte,
// [abc] or [a-z] for a set, and \ to escape. Matching works on raw bytes.
type glob []globToken

type globToken struct {
	kind   byte // '*', '?', '[' or 'l' for a literal byte
	b      byte
	ranges [][2]byte // for '[': inclusive byte ranges
}

func compileGlob(pattern string) glob {
	var tokens glob
	for i := 0; i < len(pattern); i++ {
		c := pattern[i]
		switch c {
		case '*':
			tokens = append(tokens, globToken{kind: '*'})
		case '?':
			tokens = append(tokens, globToken{kind: '?'})
		case '[':
			end := strings.IndexByte(pattern[i+1:], ']')
			if end < 0 {
				tokens = append(tokens, globToken{kind: 'l', b: '['})
				continue
			}
			tokens = append(tokens, globToken{kind: '[', ranges: parseSet(pattern[i+1 : i+1+end])})
			i += 1 + end
		case '\\':
			if i+1 < len(pattern) {
				i++
				tokens = append(tokens, globToken{kind: 'l', b: pattern[i]})
			}
		default:
			tokens = append(tokens, globToken{kind: 'l', b: c})
		}
	}
	return tokens
}

// parseSet reads the inside of [...]. Every byte stands for itself (a leading ^
// included), and x-y is a range.
func parseSet(set string) [][2]byte {
	var ranges [][2]byte
	for i := 0; i < len(set); i++ {
		if i+2 < len(set) && set[i+1] == '-' {
			ranges = append(ranges, [2]byte{set[i], set[i+2]})
			i += 2
		} else {
			ranges = append(ranges, [2]byte{set[i], set[i]})
		}
	}
	return ranges
}

func (g glob) matches(text string) bool {
	return matchFrom(g, text)
}

func matchFrom(tokens glob, text string) bool {
	for len(tokens) > 0 {
		t := tokens[0]
		switch t.kind {
		case '*':
			for skip := 0; skip <= len(text); skip++ {
				if matchFrom(tokens[1:], text[skip:]) {
					return true
				}
			}
			return false
		case '?':
			if len(text) == 0 {
				return false
			}
		case '[':
			if len(text) == 0 || !inRanges(t.ranges, text[0]) {
				return false
			}
		default:
			if len(text) == 0 || text[0] != t.b {
				return false
			}
		}
		tokens = tokens[1:]
		text = text[1:]
	}
	return len(text) == 0
}

func inRanges(ranges [][2]byte, b byte) bool {
	for _, r := range ranges {
		if r[0] <= b && b <= r[1] {
			return true
		}
	}
	return false
}
