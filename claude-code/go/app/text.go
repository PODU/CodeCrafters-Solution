package main

import (
	"fmt"
	"os"
	"strings"
	"unicode"
	"unicode/utf16"
	"unicode/utf8"
)

// Java's notion of whitespace (Character.isWhitespace), used by strip(),
// stripLeading() and isBlank(). Unlike unicode.IsSpace it excludes no-break
// spaces and U+0085, and includes the information separators U+001C..U+001F.
func isJavaWhitespace(r rune) bool {
	switch r {
	case '\t', '\n', '\v', '\f', '\r', 0x1C, 0x1D, 0x1E, 0x1F:
		return true
	case 0xA0, 0x2007, 0x202F:
		return false
	}
	return unicode.In(r, unicode.Zs, unicode.Zl, unicode.Zp)
}

func javaStrip(s string) string { return strings.TrimFunc(s, isJavaWhitespace) }

func javaStripLeading(s string) string { return strings.TrimLeftFunc(s, isJavaWhitespace) }

func javaIsBlank(s string) bool { return javaStrip(s) == "" }

// startsWithWhitespace is Character.isWhitespace(s.charAt(0)) for a non-empty s.
func startsWithWhitespace(s string) bool {
	r, _ := utf8.DecodeRuneInString(s)
	return isJavaWhitespace(r)
}

// javaLines is String.lines(): split on \n, \r\n or \r, with no empty last line
// after a final line break.
func javaLines(s string) []string {
	var lines []string
	start := 0
	for i := 0; i < len(s); i++ {
		switch s[i] {
		case '\n':
			lines = append(lines, s[start:i])
			start = i + 1
		case '\r':
			lines = append(lines, s[start:i])
			if i+1 < len(s) && s[i+1] == '\n' {
				i++
			}
			start = i + 1
		}
	}
	if start < len(s) {
		lines = append(lines, s[start:])
	}
	return lines
}

// utf16Length is a Java String's length(): its UTF-16 code units.
func utf16Length(s string) int {
	n := 0
	for _, r := range s {
		n += utf16.RuneLen(r)
	}
	return n
}

// utf16Prefix is a Java String's substring(0, n).
func utf16Prefix(s string, n int) string {
	return string(utf16.Decode(utf16.Encode([]rune(s))[:n]))
}

// readUTF8 reads a file as UTF-8 text, failing on malformed input as Java's Files.readString does.
func readUTF8(path string) (string, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return "", err
	}
	if !utf8.Valid(data) {
		return "", fmt.Errorf("malformed input: %s is not valid UTF-8", path)
	}
	return string(data), nil
}
