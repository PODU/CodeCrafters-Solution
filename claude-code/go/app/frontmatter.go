package main

import (
	"strings"
	"unicode/utf8"
)

// Frontmatter is a SKILL.md split into its YAML frontmatter and its body. The
// YAML is read as a flat map of strings, which is all skill metadata needs. It
// understands:
//
//	key: plain value         key: "double quoted\n"      key: 'single ''quoted'''
//	key: |                   key: >                       plain values that wrap
//	  literal lines            folded lines                 onto indented lines
//
// Nested maps and lists are kept as their raw text.
type Frontmatter struct {
	fields map[string]string
	body   string
}

func parseFrontmatter(text string) Frontmatter {
	normalized := strings.ReplaceAll(text, "\r\n", "\n")
	normalized = strings.TrimPrefix(normalized, "\uFEFF")
	lines := javaLines(normalized)
	if len(lines) == 0 || javaStrip(lines[0]) != "---" {
		return Frontmatter{map[string]string{}, javaStrip(normalized)} // no frontmatter: it's all body
	}
	end := -1
	for i := 1; i < len(lines); i++ {
		if javaStrip(lines[i]) == "---" {
			end = i
			break
		}
	}
	if end < 0 {
		return Frontmatter{map[string]string{}, javaStrip(normalized)}
	}
	body := javaStrip(strings.Join(lines[end+1:], "\n"))
	return Frontmatter{parseYAML(lines[1:end]), body}
}

func parseYAML(lines []string) map[string]string {
	fields := map[string]string{}
	i := 0
	for i < len(lines) {
		line := lines[i]
		if javaIsBlank(line) || strings.HasPrefix(javaStripLeading(line), "#") || startsWithWhitespace(line) {
			i++ // blank, a comment, or stray indentation that belongs to nothing
			continue
		}
		colon := strings.Index(line, ":")
		if colon <= 0 {
			i++
			continue
		}
		key := javaStrip(line[:colon])
		value := javaStrip(line[colon+1:])
		i++

		// Gather the indented lines that continue this key.
		start := i
		for i < len(lines) && (javaIsBlank(lines[i]) || startsWithWhitespace(lines[i])) {
			i++
		}
		continuation := lines[start:i]

		switch {
		case strings.HasPrefix(value, "|") || strings.HasPrefix(value, ">"):
			fields[key] = blockScalar(strings.HasPrefix(value, "|"), continuation)
		case strings.HasPrefix(value, `"`):
			fields[key] = doubleQuoted(joinFolded(value, continuation))
		case strings.HasPrefix(value, "'"):
			fields[key] = singleQuoted(joinFolded(value, continuation))
		default:
			fields[key] = stripComment(joinFolded(value, continuation))
		}
	}
	return fields
}

// joinFolded joins a plain or quoted value that wraps; the line breaks fold into single spaces.
func joinFolded(first string, continuation []string) string {
	var value strings.Builder
	value.WriteString(first)
	for _, line := range continuation {
		if !javaIsBlank(line) {
			if value.Len() > 0 {
				value.WriteString(" ")
			}
			value.WriteString(javaStrip(line))
		}
	}
	return value.String()
}

// blockScalar reads a "|" value, which keeps line breaks, or a ">" value, which
// folds them into spaces. Either way, indentation is removed.
func blockScalar(literal bool, lines []string) string {
	indent := -1
	for _, line := range lines {
		if !javaIsBlank(line) {
			leading := utf8.RuneCountInString(line) - utf8.RuneCountInString(javaStripLeading(line))
			if indent < 0 || leading < indent {
				indent = leading
			}
		}
	}
	var value strings.Builder
	for _, line := range lines {
		content := ""
		if !javaIsBlank(line) {
			content = string([]rune(line)[indent:])
		}
		if value.Len() > 0 {
			if literal || content == "" {
				value.WriteString("\n")
			} else {
				value.WriteString(" ")
			}
		}
		value.WriteString(content)
	}
	return javaStrip(value.String())
}

func doubleQuoted(raw string) string {
	var value strings.Builder
	runes := []rune(raw)
	for i := 1; i < len(runes); i++ {
		c := runes[i]
		if c == '"' {
			break
		}
		if c == '\\' && i+1 < len(runes) {
			i++
			switch escaped := runes[i]; escaped {
			case 'n':
				value.WriteRune('\n')
			case 't':
				value.WriteRune('\t')
			case '0':
				value.WriteRune(0)
			default:
				value.WriteRune(escaped) // \" \\ \/ and anything else stand for themselves
			}
		} else {
			value.WriteRune(c)
		}
	}
	return value.String()
}

func singleQuoted(raw string) string {
	var value strings.Builder
	runes := []rune(raw)
	for i := 1; i < len(runes); i++ {
		c := runes[i]
		if c == '\'' {
			if i+1 < len(runes) && runes[i+1] == '\'' {
				value.WriteRune('\'') // '' is an escaped quote
				i++
				continue
			}
			break
		}
		value.WriteRune(c)
	}
	return value.String()
}

// stripComment drops a plain value's comment, which starts at " #".
func stripComment(value string) string {
	if hash := strings.Index(value, " #"); hash >= 0 {
		value = value[:hash]
	}
	return javaStrip(value)
}
