package main

import "strconv"

var keywords = map[string]TokenType{
	"and": AND, "class": CLASS, "else": ELSE, "false": FALSE,
	"for": FOR, "fun": FUN, "if": IF, "nil": NIL,
	"or": OR, "print": PRINT, "return": RETURN, "super": SUPER,
	"this": THIS, "true": TRUE, "var": VAR, "while": WHILE,
}

// Scanner splits source text into tokens. Bad characters are reported and skipped,
// so scanning always reaches the end.
type Scanner struct {
	source   []rune
	reporter *Reporter
	tokens   []*Token
	start    int
	current  int
	line     int
}

func NewScanner(source string, reporter *Reporter) *Scanner {
	return &Scanner{source: []rune(source), reporter: reporter, line: 1}
}

func (s *Scanner) ScanTokens() []*Token {
	for !s.isAtEnd() {
		s.start = s.current
		s.scanToken()
	}
	s.tokens = append(s.tokens, &Token{Type: EOF, Lexeme: "", Line: s.line})
	return s.tokens
}

func (s *Scanner) scanToken() {
	c := s.advance()
	switch c {
	case '(':
		s.add(LEFT_PAREN, nil)
	case ')':
		s.add(RIGHT_PAREN, nil)
	case '{':
		s.add(LEFT_BRACE, nil)
	case '}':
		s.add(RIGHT_BRACE, nil)
	case ',':
		s.add(COMMA, nil)
	case '.':
		s.add(DOT, nil)
	case '-':
		s.add(MINUS, nil)
	case '+':
		s.add(PLUS, nil)
	case ';':
		s.add(SEMICOLON, nil)
	case '*':
		s.add(STAR, nil)
	case '!':
		s.add(s.pick('=', BANG_EQUAL, BANG), nil)
	case '=':
		s.add(s.pick('=', EQUAL_EQUAL, EQUAL), nil)
	case '<':
		s.add(s.pick('=', LESS_EQUAL, LESS), nil)
	case '>':
		s.add(s.pick('=', GREATER_EQUAL, GREATER), nil)
	case '/':
		if s.match('/') {
			for s.peek() != '\n' && !s.isAtEnd() {
				s.advance() // a comment runs to the end of the line
			}
		} else {
			s.add(SLASH, nil)
		}
	case ' ', '\r', '\t':
	case '\n':
		s.line++
	case '"':
		s.string()
	default:
		if isDigit(c) {
			s.number()
		} else if isAlpha(c) {
			s.identifier()
		} else {
			s.reporter.ErrorAtLine(s.line, "Unexpected character: "+string(c))
		}
	}
}

func (s *Scanner) string() {
	for s.peek() != '"' && !s.isAtEnd() {
		if s.peek() == '\n' {
			s.line++ // strings may span lines
		}
		s.advance()
	}
	if s.isAtEnd() {
		s.reporter.ErrorAtLine(s.line, "Unterminated string.")
		return
	}
	s.advance() // the closing quote
	s.add(STRING, string(s.source[s.start+1:s.current-1]))
}

func (s *Scanner) number() {
	for isDigit(s.peek()) {
		s.advance()
	}
	// A dot only belongs to the number if a digit follows it, so 123. is 123 then a DOT.
	if s.peek() == '.' && isDigit(s.peekNext()) {
		s.advance()
		for isDigit(s.peek()) {
			s.advance()
		}
	}
	value, _ := strconv.ParseFloat(string(s.source[s.start:s.current]), 64)
	s.add(NUMBER, value)
}

func (s *Scanner) identifier() {
	for isAlpha(s.peek()) || isDigit(s.peek()) {
		s.advance()
	}
	if t, ok := keywords[string(s.source[s.start:s.current])]; ok {
		s.add(t, nil)
	} else {
		s.add(IDENTIFIER, nil)
	}
}

func (s *Scanner) pick(expected rune, yes, no TokenType) TokenType {
	if s.match(expected) {
		return yes
	}
	return no
}

func (s *Scanner) match(expected rune) bool {
	if s.isAtEnd() || s.source[s.current] != expected {
		return false
	}
	s.current++
	return true
}

func (s *Scanner) peek() rune {
	if s.isAtEnd() {
		return 0
	}
	return s.source[s.current]
}

func (s *Scanner) peekNext() rune {
	if s.current+1 >= len(s.source) {
		return 0
	}
	return s.source[s.current+1]
}

func (s *Scanner) advance() rune {
	c := s.source[s.current]
	s.current++
	return c
}

func (s *Scanner) isAtEnd() bool { return s.current >= len(s.source) }

func (s *Scanner) add(t TokenType, literal any) {
	s.tokens = append(s.tokens, &Token{Type: t, Lexeme: string(s.source[s.start:s.current]), Literal: literal, Line: s.line})
}

func isDigit(c rune) bool { return c >= '0' && c <= '9' }

func isAlpha(c rune) bool { return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_' }
