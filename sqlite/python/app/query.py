"""Runs a SELECT against one table, using an index when the WHERE clause allows it."""

from collections.abc import Iterator

from app import records, sql, values
from app.btree import BTree
from app.database import Database, SchemaEntry
from app.records import Value
from app.sql import Binary, Column, CountStar, CreateTable, Expr, Literal, Select, Star


class QueryError(Exception):
    """Raised for mistakes in the query itself, like a table that doesn't exist."""


class Query:
    def __init__(self, database: Database) -> None:
        self.database = database
        self.btree = BTree(database)

    def run(self, select: Select) -> str:
        """Returns the output, one line per row."""
        schema = self.database.schema()
        table = next(
            (entry for entry in schema if entry.type == "table" and entry.table_name.lower() == select.table.lower()),
            None,
        )
        if table is None:
            raise QueryError(f"no such table: {select.table}")
        definition = sql.parse_create_table(table.sql)

        columns = _expand_star(select.columns, definition)
        for column in columns:
            _check_columns(column, definition)
        if select.where is not None:
            _check_columns(select.where, definition)

        # COUNT(*) on its own: no need to look at the rows themselves.
        counting = any(isinstance(column, CountStar) for column in columns)
        if counting and len(columns) > 1:
            raise QueryError("COUNT(*) can't be mixed with other columns here")
        if counting and select.where is None:
            return f"{self.btree.count_rows(table.root_page)}\n"

        count = 0
        lines = []
        for rowid, payload in self._candidates(schema, table, definition, select.where):
            if select.limit is not None and count >= select.limit:
                break
            row = _Row(rowid, records.decode(payload, self.database.text_encoding), definition)
            if select.where is not None and not _is_true(_evaluate(select.where, row)):
                continue
            count += 1
            if not counting:
                lines.append("|".join(values.format(_evaluate(column, row)) for column in columns) + "\n")
        return f"{count}\n" if counting else "".join(lines)

    def _candidates(
        self, schema: list[SchemaEntry], table: SchemaEntry, definition: CreateTable, where: Expr | None
    ) -> Iterator[tuple[int, bytes]]:
        """
        The rows that might match. With an index on a column the WHERE clause
        pins to one value, that's only the rows the index points at.
        Otherwise it's every row in the table.
        """
        for entry in schema:
            if entry.type != "index" or entry.sql is None or entry.table_name.lower() != table.table_name.lower():
                continue  # indexes without SQL are SQLite's own, for UNIQUE constraints
            try:
                index = sql.parse_create_index(entry.sql)
            except ValueError:
                continue  # an index on an expression, which the parser doesn't follow
            key = None if index.partial else _equality_key(where, index.columns[0])
            if key is None:
                continue
            column = _index_of(definition, index.columns[0])
            if column < 0 or column == definition.rowid_alias:
                continue
            # A numeric column stores '10' as the number 10, so look that up instead.
            search_key: Value = key
            if definition.is_numeric(column):
                number = values.as_number(key)
                if number is not None:
                    search_key = number
            for rowid in self.btree.search_index(entry.root_page, search_key):
                payload = self.btree.find_row(table.root_page, rowid)
                if payload is not None:
                    yield rowid, payload
            return
        yield from self.btree.scan_table(table.root_page)


def _equality_key(where: Expr | None, column: str) -> str | None:
    """
    If every matching row must have column = some literal, returns that literal.
    That holds for "column = literal" on its own, or as one side of an AND.
    """
    match where:
        case Binary("AND", left, right):
            key = _equality_key(left, column)
            return key if key is not None else _equality_key(right, column)
        # Text literals only: a numeric literal against a text column would need
        # the opposite conversion. _candidates turns the text into a number for
        # numeric columns.
        case Binary("=", Column(name), Literal(str() as value)) if name.lower() == column.lower():
            return value
        case Binary("=", Literal(str() as value), Column(name)) if name.lower() == column.lower():
            return value
    return None


def _expand_star(columns: list[Expr], definition: CreateTable) -> list[Expr]:
    expanded: list[Expr] = []
    for column in columns:
        if isinstance(column, Star):
            expanded.extend(Column(name) for name in definition.columns)
        else:
            expanded.append(column)
    return expanded


def _check_columns(expr: Expr, definition: CreateTable) -> None:
    match expr:
        case Column(name):
            if _index_of(definition, name) < 0 and not _is_rowid_name(name):
                raise QueryError(f"no such column: {name}")
        case Binary(_, left, right):
            _check_columns(left, definition)
            _check_columns(right, definition)


def _is_rowid_name(name: str) -> bool:
    return name.lower() in ("rowid", "oid", "_rowid_")


def _index_of(definition: CreateTable, name: str) -> int:
    for i, column in enumerate(definition.columns):
        if column.lower() == name.lower():
            return i
    return -1


class _Row:
    """One decoded row, with the INTEGER PRIMARY KEY column filled in from the rowid."""

    def __init__(self, rowid: int, values: list[Value], definition: CreateTable) -> None:
        self.rowid = rowid
        self.values = values
        self.definition = definition

    def get(self, name: str) -> Value:
        index = _index_of(self.definition, name)
        if index < 0:
            return self.rowid  # _check_columns already made sure this is rowid, oid or _rowid_
        if index == self.definition.rowid_alias:
            return self.rowid
        # Rows written before an ALTER TABLE ADD COLUMN are short the new columns.
        value = self.values[index] if index < len(self.values) else None
        if isinstance(value, int) and self.definition.is_real(index):
            return float(value)
        return value


def _evaluate(expr: Expr, row: _Row) -> Value:
    """Booleans come out as 1, 0 or None (unknown), as in SQL."""
    match expr:
        case Column(name):
            return row.get(name)
        case Literal(value):
            return value
        case Binary("AND", left, right):
            a = _evaluate(left, row)
            if a is not None and not _is_true(a):
                return 0
            b = _evaluate(right, row)
            if b is not None and not _is_true(b):
                return 0
            return None if a is None or b is None else 1
        case Binary("OR", left, right):
            a = _evaluate(left, row)
            if _is_true(a):
                return 1
            b = _evaluate(right, row)
            if _is_true(b):
                return 1
            return None if a is None or b is None else 0
        case Binary(operator, left, right):
            return _compare(operator, _evaluate(left, row), _evaluate(right, row))
    raise ValueError(f"can't evaluate {expr} per row")


def _compare(operator: str, a: Value, b: Value) -> Value:
    if a is None or b is None:
        return None  # anything compared with NULL is unknown
    comparison = values.compare_loosely(a, b)
    match operator:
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
        case _:
            raise ValueError(f"unknown operator {operator}")
    return 1 if result else 0


def _is_true(value: Value) -> bool:
    match value:
        case int() | float():
            return value != 0
        case str():
            number = values.parse_real(value.strip())
            return number is not None and number != 0
        case _:
            return False
