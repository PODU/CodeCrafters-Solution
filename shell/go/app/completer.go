package main

import (
	"bytes"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"unicode"
)

const charsToEscape = " \t'\"\\$&|<>;()*?#`!"

// Completion is what TAB should do. If Replacement is set it replaces line[WordStart:cursor];
// otherwise Choices lists what the user could pick from (empty when nothing matched).
type Completion struct {
	WordStart   int // a rune index
	Replacement *string
	Choices     []string
}

// wordUnderCursor works out which word the cursor is on, reading quotes and escapes.
type wordUnderCursor struct {
	earlier          []string
	text             string
	start            int
	afterRedirection bool
}

func scanWord(beforeCursor []rune) wordUnderCursor {
	var w wordUnderCursor
	var current []rune
	var quote rune
	finish := func(next int) {
		if len(current) > 0 {
			if !w.afterRedirection {
				w.earlier = append(w.earlier, string(current))
			}
			w.afterRedirection = false
			current = current[:0]
		}
		w.start = next
	}
	for i := 0; i < len(beforeCursor); i++ {
		c := beforeCursor[i]
		hasNext := i+1 < len(beforeCursor)
		switch {
		case quote == '\'':
			if c == '\'' {
				quote = 0
			} else {
				current = append(current, c)
			}
		case quote == '"':
			if c == '"' {
				quote = 0
			} else if c == '\\' && hasNext && strings.ContainsRune("\"\\$`", beforeCursor[i+1]) {
				i++
				current = append(current, beforeCursor[i])
			} else {
				current = append(current, c)
			}
		case c == '\'' || c == '"':
			quote = c
		case c == '\\' && hasNext:
			i++
			current = append(current, beforeCursor[i])
		case unicode.IsSpace(c):
			finish(i + 1)
		case c == '|' || c == '&':
			finish(i + 1)
			w.earlier = nil // a new command starts here
			w.afterRedirection = false
		case c == '>':
			finish(i + 1)
			w.afterRedirection = true
		default:
			current = append(current, c)
		}
	}
	w.text = string(current)
	return w
}

func (w wordUnderCursor) inCommandPosition() bool { return len(w.earlier) == 0 && !w.afterRedirection }

func (w wordUnderCursor) command() string {
	if len(w.earlier) == 0 {
		return ""
	}
	return w.earlier[0]
}

func (w wordUnderCursor) previous() string {
	if len(w.earlier) == 0 {
		return ""
	}
	return w.earlier[len(w.earlier)-1]
}

func (sh *Shell) completeLine(line []rune, cursor int) Completion {
	w := scanWord(line[:cursor])
	if w.inCommandPosition() && !strings.Contains(w.text, "/") {
		candidates := map[string]bool{}
		for _, name := range executablesStartingWith(w.text) {
			candidates[name] = false
		}
		for name := range builtinNames {
			if strings.HasPrefix(name, w.text) {
				candidates[name] = false
			}
		}
		return choose(w, "", candidates, true)
	}
	if script, ok := sh.completionScripts[w.command()]; ok && !w.afterRedirection && !w.inCommandPosition() {
		candidates := map[string]bool{}
		for _, s := range sh.runCompletionScript(script, w, line, cursor) {
			if strings.TrimSpace(s) != "" {
				candidates[s] = false
			}
		}
		// Scripts answer with exact text, so it goes in as is.
		return choose(w, "", candidates, false)
	}
	return sh.completeFilename(w)
}

func (sh *Shell) completeFilename(w wordUnderCursor) Completion {
	slash := strings.LastIndex(w.text, "/")
	dirPart, prefix := w.text[:slash+1], w.text[slash+1:]
	dir := sh.resolve(dirPart)
	if home, ok := sh.variable("HOME"); ok && strings.HasPrefix(dirPart, "~/") {
		dir = filepath.Join(home, dirPart[2:])
	}
	candidates := map[string]bool{}
	entries, _ := os.ReadDir(dir)
	for _, entry := range entries {
		if strings.HasPrefix(entry.Name(), prefix) {
			isDir := entry.IsDir()
			if entry.Type()&os.ModeSymlink != 0 {
				info, err := os.Stat(filepath.Join(dir, entry.Name()))
				isDir = err == nil && info.IsDir()
			}
			candidates[entry.Name()] = isDir
		}
	}
	return choose(w, dirPart, candidates, true)
}

func (sh *Shell) runCompletionScript(script string, w wordUnderCursor, line []rune, cursor int) []string {
	// bash's calling convention: the command, the word being completed and the word
	// before it. For `git <TAB>` the word before it is `git` itself.
	cmd := exec.Command(script, w.command(), w.text, w.previous())
	cmd.Dir = sh.cwd
	cmd.Env = append(os.Environ(),
		"COMP_LINE="+string(line),
		"COMP_POINT="+strconv.Itoa(len(string(line[:cursor]))))
	var out bytes.Buffer
	cmd.Stdout = &out // Stdin and Stderr stay nil: the null device
	if err := cmd.Run(); err != nil && out.Len() == 0 {
		return nil // a broken script is the same as having no suggestions
	}
	return strings.Split(strings.ReplaceAll(out.String(), "\r\n", "\n"), "\n")
}

// choose applies the shared rules: one match is completed in full, several are completed
// as far as they agree, and otherwise the user has a choice to make. candidates maps each
// name to whether it is a directory.
func choose(w wordUnderCursor, dirPart string, candidates map[string]bool, escape bool) Completion {
	if len(candidates) == 0 {
		return Completion{WordStart: w.start}
	}
	names := make([]string, 0, len(candidates))
	for name := range candidates {
		names = append(names, name)
	}
	sort.Strings(names)

	if len(names) == 1 {
		ending := " "
		if candidates[names[0]] {
			ending = "/"
		}
		replacement := render(dirPart+names[0], escape) + ending
		return Completion{WordStart: w.start, Replacement: &replacement}
	}

	typed := w.text[len(dirPart):]
	common := commonPrefix(names[0], names[len(names)-1])
	if len(common) > len(typed) && strings.HasPrefix(common, typed) {
		replacement := render(dirPart+common, escape)
		return Completion{WordStart: w.start, Replacement: &replacement}
	}

	choices := make([]string, len(names))
	for i, name := range names {
		choices[i] = name
		if candidates[name] {
			choices[i] += "/"
		}
	}
	return Completion{WordStart: w.start, Choices: choices}
}

// commonPrefix of the first and last names in sorted order is shared by all of them.
func commonPrefix(first, last string) string {
	a, b := []rune(first), []rune(last)
	n := 0
	for n < len(a) && n < len(b) && a[n] == b[n] {
		n++
	}
	return string(a[:n])
}

func render(text string, escape bool) string {
	if !escape {
		return text
	}
	var b strings.Builder
	for _, c := range text {
		if strings.ContainsRune(charsToEscape, c) {
			b.WriteByte('\\')
		}
		b.WriteRune(c)
	}
	return b.String()
}
