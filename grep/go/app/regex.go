package main

// A small backtracking regex engine. It understands literals, ., \d \w \s
// (and \D \W \S), [classes], ^ and $, groups with |, the quantifiers
// * + ? {n} {n,} {n,m}, and backreferences \1 to \9.
//
// Matching is continuation-passing: each node matches its piece of the text
// and then calls k with the position it stopped at, to match whatever comes
// next. If that fails, the node tries its next option. Greedy quantifiers,
// alternation and backreferences all fall out of that one idea.

import (
	"errors"
	"math"
)

// cont is what to do once a node has matched, given where it stopped.
type cont func(pos int) bool

// attempt is the state of one matching attempt: the text, plus what each group captured.
type attempt struct {
	text   []rune
	starts []int
	ends   []int
}

type node interface {
	match(a *attempt, pos int, k cont) bool
}

// charTest is anything that consumes exactly one character.
type charTest func(r rune) bool

func (t charTest) match(a *attempt, pos int, k cont) bool {
	return pos < len(a.text) && t(a.text[pos]) && k(pos+1)
}

type startOfLine struct{}

func (startOfLine) match(a *attempt, pos int, k cont) bool { return pos == 0 && k(pos) }

type endOfLine struct{}

func (endOfLine) match(a *attempt, pos int, k cont) bool { return pos == len(a.text) && k(pos) }

type sequence []node

func (s sequence) match(a *attempt, pos int, k cont) bool {
	var from func(i, p int) bool
	from = func(i, p int) bool {
		if i == len(s) {
			return k(p)
		}
		return s[i].match(a, p, func(after int) bool { return from(i+1, after) })
	}
	return from(0, pos)
}

type alternation []node

func (alt alternation) match(a *attempt, pos int, k cont) bool {
	for _, option := range alt {
		if option.match(a, pos, k) {
			return true
		}
	}
	return false
}

// group is a (...) group, which remembers what it matched for backreferences.
type group struct {
	number int
	body   node
}

func (g group) match(a *attempt, pos int, k cont) bool {
	prevStart, prevEnd := a.starts[g.number], a.ends[g.number]
	return g.body.match(a, pos, func(after int) bool {
		a.starts[g.number], a.ends[g.number] = pos, after
		if k(after) {
			return true
		}
		// This path failed, so what it captured mustn't leak into the next one tried.
		a.starts[g.number], a.ends[g.number] = prevStart, prevEnd
		return false
	})
}

// backreference is \1, \2 and so on: the exact text a group matched earlier.
type backreference int

func (b backreference) match(a *attempt, pos int, k cont) bool {
	start := a.starts[b]
	if start < 0 {
		return false // the group hasn't matched anything yet
	}
	length := a.ends[b] - start
	if pos+length > len(a.text) {
		return false
	}
	for i := 0; i < length; i++ {
		if a.text[pos+i] != a.text[start+i] {
			return false
		}
	}
	return k(pos + length)
}

// repeat is body{min,max}, greedy: take as many as possible, then give them back one at a time.
type repeat struct {
	body     node
	min, max int
}

func (r repeat) match(a *attempt, pos int, k cont) bool {
	var count func(n, p int) bool
	count = func(n, p int) bool {
		if n < r.max && r.body.match(a, p, func(after int) bool {
			// A repetition that matched nothing would loop forever, so it only
			// counts while we still owe the minimum.
			return (after != p || n < r.min) && count(n+1, after)
		}) {
			return true
		}
		return n >= r.min && k(p)
	}
	return count(0, pos)
}

type Regex struct {
	root       node
	groupCount int
}

func Compile(pattern string) (*Regex, error) {
	p := &parser{pattern: []rune(pattern)}
	root, err := p.parseAlternation()
	if err != nil {
		return nil, err
	}
	if p.pos < len(p.pattern) {
		return nil, errors.New(`Unmatched ) or \)`)
	}
	return &Regex{root: root, groupCount: p.groupCount}, nil
}

// Find returns the leftmost match starting at or after from, as start and end
// positions, and false if there's none. Among matches starting at the same
// place, the first one the pattern reaches wins.
func (re *Regex) Find(text []rune, from int) (int, int, bool) {
	for start := from; start <= len(text); start++ {
		a := &attempt{text: text, starts: make([]int, re.groupCount+1), ends: make([]int, re.groupCount+1)}
		for i := range a.starts {
			a.starts[i] = -1
		}
		end := -1
		if re.root.match(a, start, func(pos int) bool { end = pos; return true }) {
			return start, end, true
		}
	}
	return 0, 0, false
}

type parser struct {
	pattern    []rune
	pos        int
	groupCount int
}

func (p *parser) peek() rune {
	if p.pos < len(p.pattern) {
		return p.pattern[p.pos]
	}
	return 0
}

// parseAlternation reads a|b|c, up to a closing ) or the end of the pattern.
func (p *parser) parseAlternation() (node, error) {
	var options alternation
	for {
		seq, err := p.parseSequence()
		if err != nil {
			return nil, err
		}
		options = append(options, seq)
		if p.peek() != '|' {
			break
		}
		p.pos++
	}
	if len(options) == 1 {
		return options[0], nil
	}
	return options, nil
}

func (p *parser) parseSequence() (node, error) {
	var parts sequence
	for p.pos < len(p.pattern) && p.peek() != '|' && p.peek() != ')' {
		atom, err := p.parseAtom()
		if err != nil {
			return nil, err
		}
		atom, err = p.parseQuantifiers(atom)
		if err != nil {
			return nil, err
		}
		parts = append(parts, atom)
	}
	if len(parts) == 1 {
		return parts[0], nil
	}
	return parts, nil
}

func (p *parser) parseQuantifiers(atom node) (node, error) {
	for p.pos < len(p.pattern) {
		switch p.peek() {
		case '*':
			atom = repeat{atom, 0, math.MaxInt}
		case '+':
			atom = repeat{atom, 1, math.MaxInt}
		case '?':
			atom = repeat{atom, 0, 1}
		case '{':
			min, max, ok, err := p.parseBraces()
			if err != nil {
				return nil, err
			}
			if !ok {
				return atom, nil // not a real quantifier, so the { stays an ordinary character
			}
			atom = repeat{atom, min, max}
			continue
		default:
			return atom, nil
		}
		p.pos++
	}
	return atom, nil
}

// parseBraces reads {n}, {n,} or {n,m}. It leaves the position alone and
// reports false if it's none of those.
func (p *parser) parseBraces() (int, int, bool, error) {
	cursor := p.pos + 1
	number := func() (int, bool) {
		n, digits := 0, 0
		for cursor < len(p.pattern) && p.pattern[cursor] >= '0' && p.pattern[cursor] <= '9' {
			if n < math.MaxInt32 {
				n = n*10 + int(p.pattern[cursor]-'0')
			}
			cursor++
			digits++
		}
		return n, digits > 0
	}

	min, ok := number()
	if !ok {
		return 0, 0, false, nil
	}
	max := min
	if cursor < len(p.pattern) && p.pattern[cursor] == ',' {
		cursor++
		if n, ok := number(); ok {
			max = n
		} else {
			max = math.MaxInt // {n,} has no upper limit
		}
	}
	if cursor >= len(p.pattern) || p.pattern[cursor] != '}' {
		return 0, 0, false, nil
	}
	if max < min {
		return 0, 0, false, errors.New(`Invalid content of \{\}`)
	}
	p.pos = cursor + 1
	return min, max, true, nil
}

func (p *parser) parseAtom() (node, error) {
	c := p.pattern[p.pos]
	p.pos++
	switch c {
	case '(':
		p.groupCount++
		number := p.groupCount // numbered by where the ( is, so outer groups come first
		body, err := p.parseAlternation()
		if err != nil {
			return nil, err
		}
		if p.peek() != ')' {
			return nil, errors.New(`Unmatched ( or \(`)
		}
		p.pos++
		return group{number, body}, nil
	case '[':
		return p.parseClass()
	case '.':
		return charTest(func(r rune) bool { return r != '\n' }), nil
	case '^':
		return startOfLine{}, nil
	case '$':
		return endOfLine{}, nil
	case '\\':
		if p.pos >= len(p.pattern) {
			return nil, errors.New("Trailing backslash")
		}
		escaped := p.pattern[p.pos]
		p.pos++
		if escaped >= '1' && escaped <= '9' {
			return backreference(escaped - '0'), nil
		}
		return charTest(shorthandOrLiteral(escaped)), nil
	default:
		return charTest(literal(c)), nil
	}
}

// parseClass reads [abc], [^abc], [a-z0-9_], and \d or \w inside the brackets.
func (p *parser) parseClass() (node, error) {
	negated := p.peek() == '^'
	if negated {
		p.pos++
	}
	var members []func(rune) bool
	first := true
	for {
		if p.pos >= len(p.pattern) {
			return nil, errors.New("Unmatched [, [^, [:, [., or [=")
		}
		c := p.pattern[p.pos]
		p.pos++
		if c == ']' && !first {
			break // a ] straight after [ or [^ is just a character
		}
		first = false

		switch {
		case c == '\\' && p.pos < len(p.pattern):
			escaped := p.pattern[p.pos]
			p.pos++
			members = append(members, shorthandOrLiteral(escaped))
		case p.peek() == '-' && p.pos+1 < len(p.pattern) && p.pattern[p.pos+1] != ']':
			from, to := c, p.pattern[p.pos+1]
			p.pos += 2
			members = append(members, func(r rune) bool { return r >= from && r <= to })
		default:
			members = append(members, literal(c))
		}
	}
	return charTest(func(r rune) bool {
		for _, member := range members {
			if member(r) {
				return !negated
			}
		}
		return negated
	}), nil
}

func literal(c rune) func(rune) bool {
	return func(r rune) bool { return r == c }
}

// ASCII only, like grep in the C locale: \w doesn't cover accented letters.
func isDigit(r rune) bool { return r >= '0' && r <= '9' }
func isWord(r rune) bool {
	return r == '_' || isDigit(r) || (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z')
}
func isSpace(r rune) bool { return r == ' ' || (r >= '\t' && r <= '\r') }

// shorthandOrLiteral handles the letter after a backslash. Anything that isn't a
// class shorthand stands for itself, so \. is a dot and \b is just a b.
func shorthandOrLiteral(c rune) func(rune) bool {
	switch c {
	case 'd':
		return isDigit
	case 'D':
		return func(r rune) bool { return !isDigit(r) }
	case 'w':
		return isWord
	case 'W':
		return func(r rune) bool { return !isWord(r) }
	case 's':
		return isSpace
	case 'S':
		return func(r rune) bool { return !isSpace(r) }
	}
	return literal(c)
}
