package main

import (
	"strings"
	"unicode"
)

// Redirection sends fd 1 (stdout) or 2 (stderr) to a file.
type Redirection struct {
	Fd     int
	Target string
	Append bool
}

type Command struct {
	Argv         []string
	Redirections []Redirection
}

// ParsedLine is a whole input line: one command or several joined by pipes, maybe ending in &.
type ParsedLine struct {
	Commands   []Command
	Background bool
}

type SyntaxError struct{ Token string }

func (e *SyntaxError) Error() string {
	return "syntax error near unexpected token `" + e.Token + "'"
}

// parser handles quotes, escapes, $VAR expansion and the |, & and > operators in one
// pass. Expansion has to happen here because word splitting depends on the quotes.
type parser struct {
	input  []rune
	lookup func(string) (string, bool)
	pos    int

	word   strings.Builder
	inWord bool
	plain  bool // the current word has no quotes, escapes or expansions

	commands   []Command
	current    Command
	hasContent bool

	expectingTarget bool
	targetFd        int
	targetAppend    bool

	background bool
}

func parseLine(line string, lookup func(string) (string, bool)) (pl ParsedLine, err error) {
	defer func() {
		if r := recover(); r != nil {
			syntaxErr, ok := r.(*SyntaxError)
			if !ok {
				panic(r)
			}
			err = syntaxErr
		}
	}()
	p := &parser{input: []rune(line), lookup: lookup}
	return p.parse(), nil
}

func (p *parser) fail(token string) { panic(&SyntaxError{token}) }

func (p *parser) parse() ParsedLine {
	for p.pos < len(p.input) {
		c := p.input[p.pos]
		switch c {
		case '\'':
			p.singleQuoted()
		case '"':
			p.doubleQuoted()
		case '\\':
			p.escape()
		case '$':
			p.expansion(false)
		case '|':
			p.pipe()
		case '&':
			p.ampersand()
		case '>':
			p.redirection()
		case '~':
			p.tilde()
		default:
			if unicode.IsSpace(c) {
				p.endWord()
			} else {
				p.startWord()
				p.word.WriteRune(c)
			}
			p.pos++
		}
	}

	p.endWord()
	if p.expectingTarget {
		p.fail("newline")
	}
	if p.hasContent {
		p.endCommand()
	} else if len(p.commands) > 0 {
		p.fail("newline") // the line ended right after a |
	}
	return ParsedLine{Commands: p.commands, Background: p.background}
}

func (p *parser) singleQuoted() {
	p.startQuotedWord()
	end := p.pos + 1
	for end < len(p.input) && p.input[end] != '\'' {
		end++
	}
	p.word.WriteString(string(p.input[p.pos+1 : end]))
	p.pos = end + 1
}

func (p *parser) doubleQuoted() {
	p.startQuotedWord()
	p.pos++
	for p.pos < len(p.input) && p.input[p.pos] != '"' {
		c := p.input[p.pos]
		if c == '\\' && p.pos+1 < len(p.input) && strings.ContainsRune("\"\\$`\n", p.input[p.pos+1]) {
			p.word.WriteRune(p.input[p.pos+1])
			p.pos += 2
		} else if c == '$' {
			p.expansion(true)
		} else {
			p.word.WriteRune(c)
			p.pos++
		}
	}
	p.pos++
}

func (p *parser) escape() {
	p.startQuotedWord()
	if p.pos+1 < len(p.input) {
		p.word.WriteRune(p.input[p.pos+1])
	}
	p.pos += 2
}

// expansion handles $NAME and ${NAME}. Anything else starting with $ is a plain dollar sign.
func (p *parser) expansion(quoted bool) {
	var start, end, next int
	if p.pos+1 < len(p.input) && p.input[p.pos+1] == '{' {
		start = p.pos + 2
		end = start
		for end < len(p.input) && p.input[end] != '}' {
			end++
		}
		if end == len(p.input) {
			end = -1
		}
		next = end + 1
	} else {
		start = p.pos + 1
		end = start
		for end < len(p.input) && isNameChar(p.input[end]) {
			end++
		}
		next = end
	}

	if end < 0 || !isValidName(string(p.input[start:end])) {
		if !quoted {
			p.startWord()
		}
		p.word.WriteRune('$')
		p.pos++
		return
	}

	value, ok := p.lookup(string(p.input[start:end]))
	p.pos = next
	p.plain = false
	p.hasContent = true
	if !ok {
		return // an unset name adds nothing, not even an empty word
	}
	if quoted {
		p.word.WriteString(value)
		return
	}
	// Unquoted values are split on whitespace into separate words.
	for _, c := range value {
		if unicode.IsSpace(c) {
			p.endWord()
		} else {
			p.startWord()
			p.word.WriteRune(c)
		}
	}
	p.plain = false
}

func (p *parser) pipe() {
	p.endWord()
	if p.expectingTarget || !p.hasContent {
		p.fail("|")
	}
	p.endCommand()
	p.pos++
}

func (p *parser) ampersand() {
	p.endWord()
	// There's no && or mid-line &, so the only legal place is the very end.
	if p.expectingTarget || !p.hasContent || strings.TrimSpace(string(p.input[p.pos+1:])) != "" {
		p.fail("&")
	}
	p.background = true
	p.pos = len(p.input)
}

func (p *parser) redirection() {
	fd := 1
	// The 2 in `cmd 2> file` arrives as an ordinary word, so claim it here.
	// `cmd "2"> file` and `cmd a2> file` stay as normal arguments.
	if w := p.word.String(); p.inWord && p.plain && (w == "1" || w == "2") {
		fd = int(w[0] - '0')
		p.word.Reset()
		p.inWord = false
	}
	p.endWord()
	if p.expectingTarget {
		p.fail(">")
	}
	appending := p.pos+1 < len(p.input) && p.input[p.pos+1] == '>'
	if appending {
		p.pos += 2
	} else {
		p.pos++
	}
	p.expectingTarget = true
	p.targetFd = fd
	p.targetAppend = appending
	p.hasContent = true
}

func (p *parser) tilde() {
	standsAlone := p.pos+1 == len(p.input) || p.input[p.pos+1] == '/' || unicode.IsSpace(p.input[p.pos+1])
	home, ok := p.lookup("HOME")
	if !p.inWord && standsAlone && ok {
		p.startQuotedWord()
		p.word.WriteString(home)
	} else {
		p.startWord()
		p.word.WriteRune('~')
	}
	p.pos++
}

func (p *parser) startWord() {
	if !p.inWord {
		p.inWord = true
		p.plain = true
	}
	p.hasContent = true
}

func (p *parser) startQuotedWord() {
	p.startWord()
	p.plain = false
}

func (p *parser) endWord() {
	if !p.inWord {
		return
	}
	if p.expectingTarget {
		p.current.Redirections = append(p.current.Redirections, Redirection{p.targetFd, p.word.String(), p.targetAppend})
		p.expectingTarget = false
	} else {
		p.current.Argv = append(p.current.Argv, p.word.String())
	}
	p.word.Reset()
	p.inWord = false
}

func (p *parser) endCommand() {
	p.commands = append(p.commands, p.current)
	p.current = Command{}
	p.hasContent = false
}

func isNameChar(c rune) bool {
	return c == '_' || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')
}

func isValidName(name string) bool {
	if name == "" || (name[0] >= '0' && name[0] <= '9') {
		return false
	}
	for _, c := range name {
		if !isNameChar(c) {
			return false
		}
	}
	return true
}
