package main

import (
	"errors"
	"io"
	"math"
	"strconv"
	"strings"
)

// queryError is a mistake in the query itself, like a table that doesn't exist.
type queryError struct{ message string }

func (e *queryError) Error() string { return e.message }

// query runs a SELECT against one table, using an index when the WHERE clause allows it.
type query struct {
	database *database
	btree    *bTree
}

func newQuery(d *database) *query {
	return &query{database: d, btree: newBTree(d)}
}

func (q *query) run(s *selectStatement, out io.Writer) error {
	schema, err := q.database.schema()
	if err != nil {
		return err
	}
	var table *schemaEntry
	for i := range schema {
		if schema[i].entryType == "table" && strings.EqualFold(schema[i].tableName, s.table) {
			table = &schema[i]
			break
		}
	}
	if table == nil {
		return &queryError{"no such table: " + s.table}
	}
	definition, err := parseCreateTable(table.sql)
	if err != nil {
		return err
	}

	columns := expandStar(s.columns, definition)
	for _, column := range columns {
		if err := checkColumns(column, definition); err != nil {
			return err
		}
	}
	if s.where != nil {
		if err := checkColumns(s.where, definition); err != nil {
			return err
		}
	}

	// COUNT(*) on its own: no need to look at the rows themselves.
	counting := false
	for _, column := range columns {
		if _, ok := column.(countStarExpr); ok {
			counting = true
		}
	}
	if counting && len(columns) > 1 {
		return &queryError{"COUNT(*) can't be mixed with other columns here"}
	}
	if counting && s.where == nil {
		count, err := q.btree.countRows(table.rootPage)
		if err != nil {
			return err
		}
		_, err = io.WriteString(out, strconv.FormatInt(count, 10)+"\n")
		return err
	}

	var count int64
	limit := s.limit
	if limit < 0 {
		limit = math.MaxInt64
	}
	var output strings.Builder
	err = q.forEachCandidate(schema, table, definition, s.where, func(rowid int64, payload []byte) error {
		if count >= limit {
			return nil
		}
		values, err := decodeRecord(payload, q.database.textEncoding)
		if err != nil {
			return err
		}
		r := row{rowid, values, definition}
		if s.where != nil && !isTrue(evaluate(s.where, r)) {
			return nil
		}
		count++
		if !counting {
			fields := make([]string, len(columns))
			for i, column := range columns {
				fields[i] = formatValue(evaluate(column, r))
			}
			output.WriteString(strings.Join(fields, "|"))
			output.WriteByte('\n')
		}
		return nil
	})
	if err != nil {
		return err
	}
	if counting {
		_, err = io.WriteString(out, strconv.FormatInt(count, 10)+"\n")
	} else {
		_, err = io.WriteString(out, output.String())
	}
	return err
}

// forEachCandidate visits the rows that might match. With an index on a column the WHERE
// clause pins to one value, that's only the rows the index points at. Otherwise it's
// every row in the table.
func (q *query) forEachCandidate(schema []schemaEntry, table *schemaEntry, definition *createTable, where expr, visit rowVisitor) error {
	if definition.withoutRowid {
		// The table is itself an index on its primary key. Its other indexes point at
		// primary keys rather than rowids, so they aren't used.
		key, ok := equalityKey(where, definition.columns[definition.primaryKey[0]])
		if !ok {
			return q.btree.scanTable(table.rootPage, visit)
		}
		return q.btree.searchIndex(table.rootPage, key, func(_ []any, payload []byte) error {
			return visit(0, payload)
		})
	}
	for _, entry := range schema {
		if entry.entryType != "index" || entry.sql == "" || !strings.EqualFold(entry.tableName, table.tableName) {
			continue // indexes without SQL are SQLite's own, for UNIQUE constraints
		}
		index, err := parseCreateIndex(entry.sql)
		if err != nil {
			continue // an index on an expression, which the parser doesn't follow
		}
		if index.partial {
			continue
		}
		key, ok := equalityKey(where, index.columns[0])
		if !ok {
			continue
		}
		var rowids []int64
		err = q.btree.searchIndex(entry.rootPage, key, func(entry []any, _ []byte) error {
			// The last column of an index entry is the rowid.
			rowid, ok := entry[len(entry)-1].(int64)
			if len(entry) < 2 || !ok {
				return errors.New("index entry is missing its rowid")
			}
			rowids = append(rowids, rowid)
			return nil
		})
		if err != nil {
			return err
		}
		for _, rowid := range rowids {
			payload, err := q.btree.findRow(table.rootPage, rowid)
			if err != nil {
				return err
			}
			if payload != nil {
				if err := visit(rowid, payload); err != nil {
					return err
				}
			}
		}
		return nil
	}
	return q.btree.scanTable(table.rootPage, visit)
}

// equalityKey finds the literal that column must equal in every matching row, if there is one.
// That holds for "column = literal" on its own, or as one side of an AND.
func equalityKey(where expr, column string) (string, bool) {
	binary, ok := where.(binaryExpr)
	if !ok {
		return "", false
	}
	if binary.operator == "AND" {
		if key, ok := equalityKey(binary.left, column); ok {
			return key, true
		}
		return equalityKey(binary.right, column)
	}
	if binary.operator != "=" {
		return "", false
	}
	// Text keys only: the index stores numbers and text differently, and a
	// numeric literal against a text column would need type conversions.
	if key, ok := textEquality(binary.left, binary.right, column); ok {
		return key, true
	}
	return textEquality(binary.right, binary.left, column)
}

func textEquality(side, other expr, column string) (string, bool) {
	c, ok := side.(columnExpr)
	if !ok || !strings.EqualFold(c.name, column) {
		return "", false
	}
	literal, ok := other.(literalExpr)
	if !ok {
		return "", false
	}
	text, ok := literal.value.(string)
	return text, ok
}

func expandStar(columns []expr, definition *createTable) []expr {
	var expanded []expr
	for _, column := range columns {
		if _, ok := column.(starExpr); ok {
			for _, name := range definition.columns {
				expanded = append(expanded, columnExpr{name})
			}
		} else {
			expanded = append(expanded, column)
		}
	}
	return expanded
}

func checkColumns(e expr, definition *createTable) error {
	switch e := e.(type) {
	case columnExpr:
		if columnIndex(definition, e.name) < 0 && (definition.withoutRowid || !isRowidName(e.name)) {
			return &queryError{"no such column: " + e.name}
		}
	case binaryExpr:
		if err := checkColumns(e.left, definition); err != nil {
			return err
		}
		return checkColumns(e.right, definition)
	}
	return nil
}

func isRowidName(name string) bool {
	lower := strings.ToLower(name)
	return lower == "rowid" || lower == "oid" || lower == "_rowid_"
}

// row is one decoded row, with the INTEGER PRIMARY KEY column filled in from the rowid.
// values is in storage order, which differs from declared order in WITHOUT ROWID tables.
type row struct {
	rowid      int64
	values     []any
	definition *createTable
}

func columnIndex(definition *createTable, name string) int {
	for i, column := range definition.columns {
		if strings.EqualFold(column, name) {
			return i
		}
	}
	return -1
}

func (r row) get(name string) any {
	index := columnIndex(r.definition, name)
	if index < 0 {
		return r.rowid // checkColumns already made sure this is rowid, oid or _rowid_
	}
	if index == r.definition.rowidAlias {
		return r.rowid
	}
	// Rows written before an ALTER TABLE ADD COLUMN are short the new columns.
	var value any
	if stored := r.definition.storage[index]; stored < len(r.values) {
		value = r.values[stored]
	}
	if whole, ok := value.(int64); ok && r.definition.isReal(index) {
		return float64(whole)
	}
	return value
}

// evaluate works out an expression for one row. Booleans come out as 1, 0 or nil
// (unknown), as in SQL.
func evaluate(e expr, r row) any {
	switch e := e.(type) {
	case columnExpr:
		return r.get(e.name)
	case literalExpr:
		return e.value
	case binaryExpr:
		switch e.operator {
		case "AND":
			a := evaluate(e.left, r)
			if a != nil && !isTrue(a) {
				return int64(0)
			}
			b := evaluate(e.right, r)
			if b != nil && !isTrue(b) {
				return int64(0)
			}
			if a == nil || b == nil {
				return nil
			}
			return int64(1)
		case "OR":
			a := evaluate(e.left, r)
			if isTrue(a) {
				return int64(1)
			}
			b := evaluate(e.right, r)
			if isTrue(b) {
				return int64(1)
			}
			if a == nil || b == nil {
				return nil
			}
			return int64(0)
		}
		return compare(e.operator, evaluate(e.left, r), evaluate(e.right, r))
	}
	panic("can't evaluate this per row")
}

func compare(operator string, a, b any) any {
	if a == nil || b == nil {
		return nil // anything compared with NULL is unknown
	}
	comparison := compareLoosely(a, b)
	var result bool
	switch operator {
	case "=":
		result = comparison == 0
	case "!=":
		result = comparison != 0
	case "<":
		result = comparison < 0
	case "<=":
		result = comparison <= 0
	case ">":
		result = comparison > 0
	case ">=":
		result = comparison >= 0
	default:
		panic("unknown operator " + operator)
	}
	if result {
		return int64(1)
	}
	return int64(0)
}

func isTrue(value any) bool {
	switch v := value.(type) {
	case int64:
		return v != 0
	case float64:
		return v != 0
	case string:
		f, ok := parseFloat(strings.TrimSpace(v))
		return ok && f != 0
	}
	return false
}
