package main

import (
	"bufio"
	"errors"
	"io"
	"io/fs"
	"os"
	"strings"
	"unicode/utf8"
)

const (
	highlightStart = "\033[01;31m"
	highlightEnd   = "\033[m"
)

type Options struct {
	OnlyMatching bool
	Recursive    bool
	Color        string // always, never or auto
}

// Grep runs a compiled pattern over stdin or files and prints what grep would.
type Grep struct {
	re         *Regex
	opts       Options
	highlight  bool
	out        *bufio.Writer
	anyMatched bool
	anyErrors  bool
}

func NewGrep(re *Regex, opts Options) *Grep {
	return &Grep{
		re:        re,
		opts:      opts,
		highlight: opts.Color == "always" || (opts.Color == "auto" && stdoutIsTerminal()),
		out:       bufio.NewWriter(os.Stdout),
	}
}

// Run returns grep's exit code: 0 if something matched, 1 if nothing did, 2 on errors.
func (g *Grep) Run(files []string) int {
	switch {
	case len(files) == 0 && g.opts.Recursive:
		g.walk(".", "")
	case len(files) == 0:
		content, err := io.ReadAll(os.Stdin)
		if err != nil {
			g.error("(standard input): " + err.Error())
		} else {
			g.search(content, "")
		}
	default:
		showNames := len(files) > 1
		for _, name := range files {
			info, err := os.Stat(name)
			if err == nil && info.IsDir() {
				if g.opts.Recursive {
					// A trailing slash is dropped, so dir/ gives dir/fruits.txt.
					g.walk(name, strings.TrimRight(name, "/")+"/")
				} else {
					g.error(name + ": Is a directory")
				}
				continue
			}
			g.searchFile(name, name, showNames)
		}
	}

	g.out.Flush()
	if g.anyErrors {
		return 2
	}
	if g.anyMatched {
		return 0
	}
	return 1
}

// walk goes depth first, in name order. With -r every match gets its file's path in front.
func (g *Grep) walk(dir, prefix string) {
	entries, err := os.ReadDir(dir) // sorted by name
	if err != nil {
		g.error(strings.TrimSuffix(prefix, "/") + ": " + describe(err))
		return
	}
	for _, entry := range entries {
		path := dir + "/" + entry.Name()
		name := prefix + entry.Name()
		info, err := os.Stat(path) // follows symlinks, like the isDirectory check above
		if err != nil {
			continue
		}
		if info.IsDir() {
			g.walk(path, name+"/")
		} else if info.Mode().IsRegular() {
			g.searchFile(path, name, true)
		}
	}
}

func (g *Grep) searchFile(path, name string, showName bool) {
	content, err := os.ReadFile(path)
	if err != nil {
		g.error(name + ": " + describe(err))
		return
	}
	if !showName {
		name = ""
	}
	g.search(content, name)
}

func (g *Grep) search(content []byte, fileName string) {
	prefix := ""
	if fileName != "" {
		prefix = fileName + ":"
	}
	for _, raw := range splitLines(content) {
		line := decode(raw)
		if _, _, ok := g.re.Find(line, 0); !ok {
			continue
		}
		g.anyMatched = true

		// grep ends lines with \n everywhere.
		switch {
		case g.opts.OnlyMatching:
			for _, m := range g.matchesIn(line) {
				g.out.WriteString(prefix + g.paint(line[m[0]:m[1]]) + "\n")
			}
		case g.highlight:
			g.out.WriteString(prefix + g.highlightMatches(line) + "\n")
		default:
			g.out.WriteString(prefix)
			g.out.Write(raw)
			g.out.WriteByte('\n')
		}
	}
}

// matchesIn finds every non-overlapping match in the line, left to right.
// Empty matches are skipped, since there's nothing in them to print or colour.
func (g *Grep) matchesIn(line []rune) [][2]int {
	var matches [][2]int
	for from := 0; from <= len(line); {
		start, end, ok := g.re.Find(line, from)
		if !ok {
			break
		}
		if start == end {
			from = start + 1
		} else {
			matches = append(matches, [2]int{start, end})
			from = end
		}
	}
	return matches
}

func (g *Grep) highlightMatches(line []rune) string {
	var b strings.Builder
	written := 0
	for _, m := range g.matchesIn(line) {
		b.WriteString(encode(line[written:m[0]]))
		b.WriteString(g.paint(line[m[0]:m[1]]))
		written = m[1]
	}
	b.WriteString(encode(line[written:]))
	return b.String()
}

func (g *Grep) paint(text []rune) string {
	if g.highlight {
		return highlightStart + encode(text) + highlightEnd
	}
	return encode(text)
}

func (g *Grep) error(message string) {
	g.out.Flush()
	os.Stderr.WriteString("grep: " + message + "\n")
	g.anyErrors = true
}

func describe(err error) string {
	switch {
	case errors.Is(err, fs.ErrNotExist):
		return "No such file or directory"
	case errors.Is(err, fs.ErrPermission):
		return "Permission denied"
	}
	var pathErr *fs.PathError
	if errors.As(err, &pathErr) {
		return pathErr.Err.Error()
	}
	return err.Error()
}

// splitLines splits on \n. A newline at the very end finishes the last line
// rather than starting a new one. Completely empty input still counts as one
// empty line, so a pattern like \d? can match it.
func splitLines(content []byte) [][]byte {
	var lines [][]byte
	start := 0
	for i, b := range content {
		if b == '\n' {
			lines = append(lines, content[start:i])
			start = i + 1
		}
	}
	if start < len(content) || len(content) == 0 {
		lines = append(lines, content[start:])
	}
	return lines
}

// Bytes that aren't valid UTF-8 become runes in the U+DC80-U+DCFF range, which
// real UTF-8 can never produce, so encode can turn them back into the same bytes.
const rawByteBase = 0xDC00

func decode(b []byte) []rune {
	runes := make([]rune, 0, len(b))
	for len(b) > 0 {
		r, size := utf8.DecodeRune(b)
		if r == utf8.RuneError && size <= 1 {
			r = rawByteBase + rune(b[0])
			size = 1
		}
		runes = append(runes, r)
		b = b[size:]
	}
	return runes
}

func encode(runes []rune) string {
	buf := make([]byte, 0, len(runes))
	for _, r := range runes {
		if r >= rawByteBase+0x80 && r <= rawByteBase+0xFF {
			buf = append(buf, byte(r-rawByteBase))
		} else {
			buf = utf8.AppendRune(buf, r)
		}
	}
	return string(buf)
}

func stdoutIsTerminal() bool {
	info, err := os.Stdout.Stat()
	return err == nil && info.Mode()&os.ModeCharDevice != 0
}
