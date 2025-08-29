package main

import (
	"fmt"
	"io"
	"os"
	"strings"
)

// History keeps the command history in memory and knows how to sync it with a file.
type History struct {
	entries []string
	saved   int // entries before this index are already on disk, so -a skips them
}

func (h *History) add(line string) { h.entries = append(h.entries, line) }

func (h *History) clear() {
	h.entries = nil
	h.saved = 0
}

// print shows the most recent entries, numbered from 1 over the whole history.
func (h *History) print(out io.Writer, limit int) {
	start := max(0, len(h.entries)-limit)
	for i := start; i < len(h.entries); i++ {
		fmt.Fprintf(out, "%5d  %s\n", i+1, h.entries[i])
	}
}

func (h *History) readFrom(path string) error {
	data, err := os.ReadFile(path)
	if err != nil {
		return err
	}
	for _, line := range strings.Split(strings.ReplaceAll(string(data), "\r\n", "\n"), "\n") {
		if strings.TrimSpace(line) != "" {
			h.entries = append(h.entries, line)
		}
	}
	return nil
}

func (h *History) writeTo(path string) error {
	if err := writeLines(path, h.entries, os.O_WRONLY|os.O_CREATE|os.O_TRUNC); err != nil {
		return err
	}
	h.saved = len(h.entries)
	return nil
}

func (h *History) appendUnsavedTo(path string) error {
	if err := writeLines(path, h.entries[h.saved:], os.O_WRONLY|os.O_CREATE|os.O_APPEND); err != nil {
		return err
	}
	h.saved = len(h.entries)
	return nil
}

// loadAtStartup reads HISTFILE. A missing file just means starting with no history.
func (h *History) loadAtStartup(path string) {
	_ = h.readFrom(path)
	h.saved = len(h.entries)
}

func writeLines(path string, lines []string, flags int) error {
	f, err := os.OpenFile(path, flags, 0o644)
	if err != nil {
		return err
	}
	var b strings.Builder
	for _, line := range lines {
		b.WriteString(line)
		b.WriteByte('\n')
	}
	_, err = f.WriteString(b.String())
	if closeErr := f.Close(); err == nil {
		err = closeErr
	}
	return err
}
