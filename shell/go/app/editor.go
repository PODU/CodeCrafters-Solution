package main

import (
	"fmt"
	"os"
	"strings"
	"unicode/utf8"
)

const (
	keyCtrlA     = 1
	keyCtrlC     = 3
	keyCtrlD     = 4
	keyCtrlE     = 5
	keyBackspace = 8
	keyTab       = 9
	keyNewline   = 10
	keyReturn    = 13
	keyCtrlU     = 21
	keyEscape    = 27
	keyDelete    = 127

	bell      = "\a"
	clearLine = "\r\x1b[K"
)

// LineEditor is a small stand-in for readline: typing, cursor keys, history and TAB.
type LineEditor struct {
	sh       *Shell
	terminal *terminal
	prompt   string
	line     []rune
	cursor   int
}

func newLineEditor(sh *Shell) *LineEditor {
	return &LineEditor{sh: sh, terminal: newTerminal()}
}

func write(s string) { _, _ = os.Stdout.WriteString(s) }

func moveLeft(columns int) string {
	if columns == 0 {
		return ""
	}
	return fmt.Sprintf("\x1b[%dD", columns)
}

// readByte reads one byte straight from the descriptor. Buffering could swallow input
// meant for the program the user is about to run. It returns -1 at end of input.
func readByte() int {
	var b [1]byte
	for {
		n, err := os.Stdin.Read(b[:])
		if n == 1 {
			return int(b[0])
		}
		if err != nil {
			return -1
		}
	}
}

func (e *LineEditor) readLine(prompt string) (string, bool) {
	// Go raw before showing the prompt, so nothing typed straight away gets echoed by
	// the terminal behind our back. Without a terminal the editor still runs.
	e.terminal.enterRawMode()
	defer e.terminal.leaveRawMode()
	write(prompt)
	return e.edit(prompt)
}

func (e *LineEditor) edit(prompt string) (string, bool) {
	history := e.sh.history
	e.prompt = prompt
	e.line = nil
	e.cursor = 0
	position := len(history.entries)
	unfinished := ""
	lastWasTab := false

	for {
		key := readByte()
		switch {
		case key == -1:
			return string(e.line), len(e.line) > 0
		case key == keyNewline || key == keyReturn:
			write("\n")
			return string(e.line), true
		case key == keyTab:
			e.complete(lastWasTab)
		case key == keyBackspace || key == keyDelete:
			e.deleteBeforeCursor()
		case key == keyEscape:
			if readByte() != '[' {
				break
			}
			switch readByte() {
			case 'A':
				if position > 0 {
					if position == len(history.entries) {
						unfinished = string(e.line)
					}
					position--
					e.replaceLine(history.entries[position])
				}
			case 'B':
				if position < len(history.entries) {
					position++
					if position == len(history.entries) {
						e.replaceLine(unfinished)
					} else {
						e.replaceLine(history.entries[position])
					}
				}
			case 'C':
				e.moveCursor(min(e.cursor+1, len(e.line)))
			case 'D':
				e.moveCursor(max(e.cursor-1, 0))
			case 'H':
				e.moveCursor(0)
			case 'F':
				e.moveCursor(len(e.line))
			case '3':
				readByte() // the ~ that ends the Delete key's sequence
				e.deleteAtCursor()
			}
		case key == keyCtrlA:
			e.moveCursor(0)
		case key == keyCtrlE:
			e.moveCursor(len(e.line))
		case key == keyCtrlU:
			e.line = append([]rune{}, e.line[e.cursor:]...)
			e.cursor = 0
			e.redraw()
		case key == keyCtrlC:
			write("^C\n" + prompt)
			e.line = nil
			e.cursor = 0
			position = len(history.entries)
			unfinished = ""
		case key == keyCtrlD:
			if len(e.line) == 0 {
				write("\n")
				return "", false
			}
			e.deleteAtCursor()
		case key >= 0x20:
			e.insert(readCharacter(key))
		}
		lastWasTab = key == keyTab
	}
}

// readCharacter finishes a UTF-8 sequence, whose first byte says how many bytes follow.
func readCharacter(first int) []rune {
	extra := 0
	switch {
	case first >= 0xF0:
		extra = 3
	case first >= 0xE0:
		extra = 2
	case first >= 0xC0:
		extra = 1
	}
	buf := []byte{byte(first)}
	for i := 0; i < extra; i++ {
		buf = append(buf, byte(readByte()))
	}
	r, _ := utf8.DecodeRune(buf)
	return []rune{r}
}

func (e *LineEditor) complete(again bool) {
	c := e.sh.completeLine(e.line, e.cursor)
	switch {
	case c.Replacement != nil:
		repl := []rune(*c.Replacement)
		line := append([]rune{}, e.line[:c.WordStart]...)
		line = append(line, repl...)
		e.line = append(line, e.line[e.cursor:]...)
		e.cursor = c.WordStart + len(repl)
		e.redraw()
	case again && len(c.Choices) > 0:
		write("\n" + strings.Join(c.Choices, "  ") + "\n")
		e.redraw()
	default:
		write(bell)
	}
}

func (e *LineEditor) insert(text []rune) {
	line := append([]rune{}, e.line[:e.cursor]...)
	line = append(line, text...)
	e.line = append(line, e.line[e.cursor:]...)
	e.cursor += len(text)
	rest := string(e.line[e.cursor:])
	write(string(text) + rest + moveLeft(len(e.line)-e.cursor))
}

func (e *LineEditor) deleteBeforeCursor() {
	if e.cursor == 0 {
		return
	}
	e.line = append(e.line[:e.cursor-1], e.line[e.cursor:]...)
	e.cursor--
	rest := e.line[e.cursor:]
	write("\b" + string(rest) + " " + moveLeft(len(rest)+1))
}

func (e *LineEditor) deleteAtCursor() {
	if e.cursor == len(e.line) {
		return
	}
	e.line = append(e.line[:e.cursor], e.line[e.cursor+1:]...)
	rest := e.line[e.cursor:]
	write(string(rest) + " " + moveLeft(len(rest)+1))
}

func (e *LineEditor) moveCursor(position int) {
	if position < e.cursor {
		write(moveLeft(e.cursor - position))
	} else if position > e.cursor {
		write(fmt.Sprintf("\x1b[%dC", position-e.cursor))
	}
	e.cursor = position
}

func (e *LineEditor) replaceLine(text string) {
	e.line = []rune(text)
	e.cursor = len(e.line)
	e.redraw()
}

func (e *LineEditor) redraw() {
	write(clearLine + e.prompt + string(e.line) + moveLeft(len(e.line)-e.cursor))
}
