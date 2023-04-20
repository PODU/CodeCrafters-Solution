package main

import (
	"fmt"
	"slices"
	"strconv"
	"strings"
	"unicode"
	"unicode/utf8"
)

// A small hand-written SQL parser. It knows SELECT ... FROM ... WHERE ... LIMIT, plus
// enough of CREATE TABLE and CREATE INDEX to read the schema.

// expr is one of columnExpr, literalExpr, binaryExpr, countStarExpr or starExpr.
type expr any

type columnExpr struct{ name string }

type literalExpr struct{ value any }

type binaryExpr struct {
	operator    string
	left, right expr
}

type countStarExpr struct{}

type starExpr struct{}

// selectStatement has limit -1 when there's no LIMIT.
type selectStatement struct {
	columns []expr
	table   string
	where   expr
	limit   int64
}

// createTable is the columns of a table, in the order they're declared, with their declared
// types ("" if none). rowidAlias is the INTEGER PRIMARY KEY column, or -1. That column is
// stored as NULL, because its real value is the rowid.
//
// A WITHOUT ROWID table is stored as an index b-tree keyed by its primary key, and its
// records hold the primary key columns first, then the rest in declared order. storage
// says where each declared column sits in the record.
type createTable struct {
	name         string
	columns      []string
	types        []string
	rowidAlias   int
	withoutRowid bool
	primaryKey   []int // declared column numbers, in primary key order
	storage      []int
}

// isReal tells whether a column has REAL affinity. SQLite stores a whole-number REAL as
// an integer to save space, and turns it back into a REAL when reading. A column has REAL
// affinity when its type mentions REAL, FLOA or DOUB, and not INT.
// https://www.sqlite.org/datatype3.html#determination_of_column_affinity
func (t *createTable) isReal(column int) bool {
	declared := strings.ToUpper(t.types[column])
	for _, other := range []string{"INT", "CHAR", "CLOB", "TEXT", "BLOB"} {
		if strings.Contains(declared, other) {
			return false
		}
	}
	return strings.Contains(declared, "REAL") || strings.Contains(declared, "FLOA") ||
		strings.Contains(declared, "DOUB")
}

// createIndex is partial when the index has a WHERE clause of its own, so it only covers some rows.
type createIndex struct {
	name    string
	table   string
	columns []string
	partial bool
}

type tokenKind int

const (
	wordToken   tokenKind = iota // a keyword or a bare name
	quotedToken                  // a name in "", `` or [] quotes
	stringToken
	numberToken
	symbolToken
	endToken
)

var tokenKindNames = map[tokenKind]string{
	wordToken: "word", quotedToken: "quoted", stringToken: "string",
	numberToken: "number", symbolToken: "symbol", endToken: "end",
}

type token struct {
	kind tokenKind
	text string
}

func (t token) is(keyword string) bool {
	return (t.kind == wordToken || t.kind == symbolToken) && strings.EqualFold(t.text, keyword)
}

func (t token) isName() bool {
	return t.kind == wordToken || t.kind == quotedToken
}

// parseError is how the parser bails out. The parse functions recover it and return it.
type parseError struct{ message string }

func (e *parseError) Error() string { return e.message }

func fail(format string, args ...any) {
	panic(&parseError{fmt.Sprintf(format, args...)})
}

func tokenize(sql string) []token {
	var tokens []token
	at := func(i int) rune {
		r, _ := utf8.DecodeRuneInString(sql[i:])
		return r
	}
	i := 0
	for i < len(sql) {
		c, width := utf8.DecodeRuneInString(sql[i:])
		switch {
		case unicode.IsSpace(c):
			i += width
		case strings.HasPrefix(sql[i:], "--"):
			end := strings.IndexByte(sql[i:], '\n')
			if end < 0 {
				i = len(sql)
			} else {
				i += end
			}
		case c == '\'' || c == '"' || c == '`' || c == '[':
			closing := c
			if c == '[' {
				closing = ']'
			}
			var text strings.Builder
			i++
			for {
				if i >= len(sql) {
					fail("unterminated %c in: %s", c, sql)
				}
				d, width := utf8.DecodeRuneInString(sql[i:])
				i += width
				if d == closing {
					// A doubled quote stands for one quote character.
					if closing != ']' && i < len(sql) && at(i) == closing {
						text.WriteRune(closing)
						i++
						continue
					}
					break
				}
				text.WriteRune(d)
			}
			kind := quotedToken
			if c == '\'' {
				kind = stringToken
			}
			tokens = append(tokens, token{kind, text.String()})
		case unicode.IsDigit(c) || (c == '.' && i+1 < len(sql) && unicode.IsDigit(at(i+1))):
			start := i
			for i < len(sql) {
				d, width := utf8.DecodeRuneInString(sql[i:])
				if !unicode.IsLetter(d) && !unicode.IsDigit(d) && d != '.' {
					break
				}
				i += width
			}
			tokens = append(tokens, token{numberToken, sql[start:i]})
		case unicode.IsLetter(c) || c == '_':
			start := i
			for i < len(sql) {
				d, width := utf8.DecodeRuneInString(sql[i:])
				if !unicode.IsLetter(d) && !unicode.IsDigit(d) && d != '_' && d != '$' {
					break
				}
				i += width
			}
			tokens = append(tokens, token{wordToken, sql[start:i]})
		default:
			two := ""
			if i+1 < len(sql) {
				two = sql[i : i+2]
			}
			if slices.Contains([]string{"<=", ">=", "<>", "!=", "=="}, two) {
				tokens = append(tokens, token{symbolToken, two})
				i += 2
			} else {
				tokens = append(tokens, token{symbolToken, sql[i : i+width]})
				i += width
			}
		}
	}
	return append(tokens, token{endToken, ""})
}

type parser struct {
	tokens   []token
	position int
}

// parse runs one of the parser's methods, turning a parseError back into a returned error.
func parse[T any](sql string, method func(*parser) T) (result T, err error) {
	defer func() {
		if r := recover(); r != nil {
			e, ok := r.(*parseError)
			if !ok {
				panic(r)
			}
			err = e
		}
	}()
	return method(&parser{tokens: tokenize(sql)}), nil
}

func parseSelect(sql string) (*selectStatement, error) {
	return parse(sql, func(p *parser) *selectStatement {
		s := p.selectStatement()
		p.finish()
		return s
	})
}

func parseCreateTable(sql string) (*createTable, error) {
	return parse(sql, (*parser).createTable)
}

func parseCreateIndex(sql string) (*createIndex, error) {
	return parse(sql, (*parser).createIndex)
}

func (p *parser) selectStatement() *selectStatement {
	p.expect("SELECT")
	var columns []expr
	for {
		columns = append(columns, p.resultColumn())
		if !p.accept(",") {
			break
		}
	}
	p.expect("FROM")
	table := p.name()

	var where expr
	if p.accept("WHERE") {
		where = p.expression()
	}
	limit := int64(-1)
	if p.accept("LIMIT") {
		text := p.expectKind(numberToken).text
		n, err := strconv.ParseInt(text, 10, 64)
		if err != nil {
			fail("bad LIMIT: %s", text)
		}
		limit = n
	}
	return &selectStatement{columns, table, where, limit}
}

func (p *parser) resultColumn() expr {
	if p.accept("*") {
		return starExpr{}
	}
	if p.peek().is("COUNT") && p.tokens[p.position+1].is("(") {
		p.position += 2
		p.expect("*")
		p.expect(")")
		return countStarExpr{}
	}
	column := p.expression()
	if p.accept("AS") {
		p.name() // aliases don't show up in the output, so there's nothing to keep
	}
	return column
}

// Precedence, loosest first: OR, AND, comparisons.

func (p *parser) expression() expr {
	left := p.and()
	for p.accept("OR") {
		left = binaryExpr{"OR", left, p.and()}
	}
	return left
}

func (p *parser) and() expr {
	left := p.comparison()
	for p.accept("AND") {
		left = binaryExpr{"AND", left, p.comparison()}
	}
	return left
}

func (p *parser) comparison() expr {
	left := p.primary()
	for _, operator := range []string{"=", "==", "!=", "<>", "<=", ">=", "<", ">"} {
		if p.accept(operator) {
			switch operator {
			case "==":
				operator = "="
			case "<>":
				operator = "!="
			}
			return binaryExpr{operator, left, p.primary()}
		}
	}
	return left
}

func (p *parser) primary() expr {
	t := p.peek()
	if p.accept("(") {
		inner := p.expression()
		p.expect(")")
		return inner
	}
	if p.accept("-") {
		return literalExpr{negate(number(p.expectKind(numberToken).text))}
	}
	if t.kind == stringToken {
		p.position++
		return literalExpr{t.text}
	}
	if t.kind == numberToken {
		p.position++
		return literalExpr{number(t.text)}
	}
	if p.accept("NULL") {
		return literalExpr{nil}
	}
	column := p.name()
	if p.accept(".") {
		column = p.name() // table.column: there's only ever one table, so drop its name
	}
	return columnExpr{column}
}

func number(text string) any {
	if n, err := strconv.ParseInt(text, 10, 64); err == nil {
		return n
	}
	if f, ok := parseFloat(text); ok {
		return f
	}
	fail("bad number: %s", text)
	return nil
}

func negate(number any) any {
	if n, ok := number.(int64); ok {
		return -n
	}
	return -number.(float64)
}

// createTable reads CREATE TABLE name (column type constraints..., table constraints...).
// Constraints are skipped, except to spot the INTEGER PRIMARY KEY.
func (p *parser) createTable() *createTable {
	p.expect("CREATE")
	if !p.accept("TEMP") {
		p.accept("TEMPORARY")
	}
	p.expect("TABLE")
	p.skipIfNotExists()
	name := p.qualifiedName()
	p.expect("(")

	table := &createTable{name: name, rowidAlias: -1}
	var integerColumns []string
	var primaryKey []string
	for {
		definition := p.definitionTokens()
		first := definition[0]
		if first.is("CONSTRAINT") || first.is("PRIMARY") || first.is("UNIQUE") ||
			first.is("CHECK") || first.is("FOREIGN") {
			// A table constraint. PRIMARY KEY (x) makes x the rowid, if x is an INTEGER column.
			if first.is("PRIMARY") && len(definition) == 5 && slices.Contains(integerColumns, definition[3].text) {
				table.rowidAlias = slices.Index(table.columns, definition[3].text)
			}
			if start := slices.IndexFunc(definition, func(t token) bool { return t.is("PRIMARY") }); start >= 0 {
				primaryKey = constraintColumns(definition[start:])
			}
		} else {
			table.columns = append(table.columns, first.text)
			table.types = append(table.types, declaredType(definition))
			integerType := len(definition) > 1 && definition[1].is("INTEGER")
			if integerType {
				integerColumns = append(integerColumns, first.text)
			}
			for i := 1; i+1 < len(definition); i++ {
				if definition[i].is("PRIMARY") && definition[i+1].is("KEY") {
					primaryKey = []string{first.text}
					if integerType && !(i+2 < len(definition) && definition[i+2].is("DESC")) {
						table.rowidAlias = len(table.columns) - 1
					}
				}
			}
		}
		if !p.accept(",") {
			break
		}
	}
	p.expect(")")
	// Table options, like WITHOUT ROWID and STRICT, come after the closing bracket.
	for p.peek().kind != endToken {
		if p.accept("WITHOUT") {
			if p.accept("ROWID") {
				table.withoutRowid = true
			}
		} else {
			p.position++
		}
	}

	for _, name := range primaryKey {
		if i := columnNumber(table.columns, name); i >= 0 && !slices.Contains(table.primaryKey, i) {
			table.primaryKey = append(table.primaryKey, i)
		}
	}
	table.storage = make([]int, len(table.columns))
	for i := range table.storage {
		table.storage[i] = i
	}
	if table.withoutRowid {
		if len(table.primaryKey) == 0 {
			fail("WITHOUT ROWID table has no PRIMARY KEY")
		}
		table.rowidAlias = -1 // there's no rowid to alias
		next := 0
		for _, i := range table.primaryKey {
			table.storage[i] = next
			next++
		}
		for i := range table.columns {
			if !slices.Contains(table.primaryKey, i) {
				table.storage[i] = next
				next++
			}
		}
	}
	return table
}

func columnNumber(columns []string, name string) int {
	return slices.IndexFunc(columns, func(c string) bool { return strings.EqualFold(c, name) })
}

// constraintColumns is the column names in "PRIMARY KEY (a COLLATE x DESC, b, ...)": the
// first word after the bracket and after each comma at the top level.
func constraintColumns(definition []token) []string {
	var names []string
	depth := 0
	expectName := false
	for _, t := range definition {
		switch {
		case t.is("("):
			depth++
			expectName = depth == 1
			continue
		case t.is(")"):
			depth--
		case depth == 1 && t.is(","):
			expectName = true
			continue
		case depth == 1 && expectName:
			names = append(names, t.text)
		}
		expectName = false
	}
	return names
}

var columnConstraints = []string{
	"CONSTRAINT", "PRIMARY", "NOT", "NULL", "UNIQUE", "CHECK", "DEFAULT",
	"COLLATE", "REFERENCES", "GENERATED", "AS",
}

// declaredType is the words after a column's name and before its first constraint, like "VARCHAR ( 20 )".
func declaredType(definition []token) string {
	var words []string
	for _, t := range definition[1:] {
		if slices.ContainsFunc(columnConstraints, t.is) {
			break
		}
		words = append(words, t.text)
	}
	return strings.Join(words, " ")
}

// definitionTokens is the tokens of one column or constraint definition, up to the comma
// or bracket that ends it.
func (p *parser) definitionTokens() []token {
	var definition []token
	depth := 0
	for {
		t := p.peek()
		if t.kind == endToken {
			fail("CREATE TABLE ended early")
		}
		if depth == 0 && (t.is(",") || t.is(")")) {
			if len(definition) == 0 {
				fail("empty column definition")
			}
			return definition
		}
		if t.is("(") {
			depth++
		} else if t.is(")") {
			depth--
		}
		definition = append(definition, t)
		p.position++
	}
}

// createIndex reads CREATE [UNIQUE] INDEX [IF NOT EXISTS] name ON table (column [COLLATE x] [ASC|DESC], ...)
func (p *parser) createIndex() *createIndex {
	p.expect("CREATE")
	p.accept("UNIQUE")
	p.expect("INDEX")
	p.skipIfNotExists()
	name := p.qualifiedName()
	p.expect("ON")
	table := p.name()
	p.expect("(")
	var columns []string
	for {
		columns = append(columns, p.name())
		if p.accept("COLLATE") {
			p.name()
		}
		if !p.accept("ASC") {
			p.accept("DESC")
		}
		if !p.accept(",") {
			break
		}
	}
	p.expect(")")
	return &createIndex{name, table, columns, p.accept("WHERE")}
}

func (p *parser) skipIfNotExists() {
	if p.accept("IF") {
		p.expect("NOT")
		p.expect("EXISTS")
	}
}

// qualifiedName is a name, possibly with a schema in front of it, as in main.apples.
func (p *parser) qualifiedName() string {
	name := p.name()
	if p.accept(".") {
		name = p.name()
	}
	return name
}

func (p *parser) peek() token {
	return p.tokens[p.position]
}

func (p *parser) accept(text string) bool {
	if p.peek().is(text) {
		p.position++
		return true
	}
	return false
}

func (p *parser) expect(text string) {
	if !p.accept(text) {
		p.fail("expected " + strings.ToUpper(text))
	}
}

func (p *parser) expectKind(kind tokenKind) token {
	t := p.peek()
	if t.kind != kind {
		p.fail("expected a " + tokenKindNames[kind])
	}
	p.position++
	return t
}

func (p *parser) name() string {
	t := p.peek()
	if !t.isName() && t.kind != stringToken {
		p.fail("expected a name")
	}
	p.position++
	return t.text
}

func (p *parser) finish() {
	p.accept(";")
	if p.peek().kind != endToken {
		p.fail("unexpected text")
	}
}

func (p *parser) fail(message string) {
	near := "the end"
	if t := p.peek(); t.kind != endToken {
		near = `"` + t.text + `"`
	}
	fail("%s near %s", message, near)
}
