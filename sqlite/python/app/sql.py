"""
A small hand-written SQL parser. It knows SELECT ... FROM ... WHERE ... LIMIT,
plus enough of CREATE TABLE and CREATE INDEX to read the schema.
"""

from dataclasses import dataclass
from enum import Enum, auto

from app import values
from app.records import Value


@dataclass(frozen=True)
class Column:
    name: str


@dataclass(frozen=True)
class Literal:
    value: Value


@dataclass(frozen=True)
class Binary:
    operator: str
    left: Expr
    right: Expr


@dataclass(frozen=True)
class CountStar:
    pass


@dataclass(frozen=True)
class Star:
    pass


type Expr = Column | Literal | Binary | CountStar | Star


@dataclass(frozen=True)
class Select:
    columns: list[Expr]
    table: str
    where: Expr | None
    limit: int | None


@dataclass(frozen=True)
class CreateTable:
    """
    The columns of a table, in the order they're stored, with their declared
    types ("" if none). rowid_alias is the INTEGER PRIMARY KEY column, or -1.
    That column is stored as NULL, because its real value is the rowid.
    """

    name: str
    columns: list[str]
    types: list[str]
    rowid_alias: int

    def is_real(self, column: int) -> bool:
        """
        SQLite stores a whole-number REAL as an integer to save space, and
        turns it back into a REAL when reading. A column has REAL affinity
        when its type mentions REAL, FLOA or DOUB, and not INT.
        https://www.sqlite.org/datatype3.html#determination_of_column_affinity
        """
        declared = self.types[column].upper()
        if any(word in declared for word in ("INT", "CHAR", "CLOB", "TEXT", "BLOB")):
            return False
        return any(word in declared for word in ("REAL", "FLOA", "DOUB"))

    def is_numeric(self, column: int) -> bool:
        """
        Whether the column has INTEGER, REAL or NUMERIC affinity, so text
        compared with it is turned into a number first when it looks like one.
        Types mentioning CHAR, CLOB or TEXT are TEXT; BLOB or no type is BLOB.
        """
        declared = self.types[column].upper()
        if "INT" in declared:
            return True
        if any(word in declared for word in ("CHAR", "CLOB", "TEXT", "BLOB")):
            return False
        return declared != ""


@dataclass(frozen=True)
class CreateIndex:
    """partial means the index has a WHERE clause of its own, so it only covers some rows."""

    name: str
    table: str
    columns: list[str]
    partial: bool


def parse_select(sql: str) -> Select:
    parser = _Parser(sql)
    select = parser.select()
    parser.finish()
    return select


def parse_create_table(sql: str) -> CreateTable:
    return _Parser(sql).create_table()


def parse_create_index(sql: str) -> CreateIndex:
    return _Parser(sql).create_index()


class _Kind(Enum):
    WORD = auto()
    QUOTED = auto()
    STRING = auto()
    NUMBER = auto()
    SYMBOL = auto()
    END = auto()


@dataclass(frozen=True)
class _Token:
    """WORD is a keyword or a bare name, QUOTED a name in "", `` or [] quotes."""

    kind: _Kind
    text: str

    def matches(self, keyword: str) -> bool:
        return self.kind in (_Kind.WORD, _Kind.SYMBOL) and self.text.upper() == keyword.upper()

    def is_name(self) -> bool:
        return self.kind in (_Kind.WORD, _Kind.QUOTED)


def _tokenize(sql: str) -> list[_Token]:
    tokens = []
    i = 0
    while i < len(sql):
        c = sql[i]
        if c.isspace():
            i += 1
        elif sql.startswith("--", i):
            end = sql.find("\n", i)
            i = len(sql) if end < 0 else end
        elif c in "'\"`[":
            close = "]" if c == "[" else c
            text = []
            i += 1
            while True:
                if i >= len(sql):
                    raise ValueError(f"unterminated {c} in: {sql}")
                d = sql[i]
                i += 1
                if d == close:
                    # A doubled quote stands for one quote character.
                    if close != "]" and i < len(sql) and sql[i] == close:
                        text.append(close)
                        i += 1
                        continue
                    break
                text.append(d)
            tokens.append(_Token(_Kind.STRING if c == "'" else _Kind.QUOTED, "".join(text)))
        elif c.isdecimal() or (c == "." and i + 1 < len(sql) and sql[i + 1].isdecimal()):
            start = i
            while i < len(sql) and (sql[i].isalnum() or sql[i] == "."):
                i += 1
            tokens.append(_Token(_Kind.NUMBER, sql[start:i]))
        elif c.isalpha() or c == "_":
            start = i
            while i < len(sql) and (sql[i].isalnum() or sql[i] in "_$"):
                i += 1
            tokens.append(_Token(_Kind.WORD, sql[start:i]))
        else:
            two = sql[i : i + 2]
            if two in ("<=", ">=", "<>", "!=", "=="):
                tokens.append(_Token(_Kind.SYMBOL, two))
                i += 2
            else:
                tokens.append(_Token(_Kind.SYMBOL, c))
                i += 1
    tokens.append(_Token(_Kind.END, ""))
    return tokens


_COLUMN_CONSTRAINTS = (
    "CONSTRAINT", "PRIMARY", "NOT", "NULL", "UNIQUE", "CHECK", "DEFAULT",
    "COLLATE", "REFERENCES", "GENERATED", "AS",
)  # fmt: skip


class _Parser:
    def __init__(self, sql: str) -> None:
        self.tokens = _tokenize(sql)
        self.position = 0

    def select(self) -> Select:
        self.expect("SELECT")
        columns = [self.result_column()]
        while self.accept(","):
            columns.append(self.result_column())
        self.expect("FROM")
        table = self.name()

        where = None
        if self.accept("WHERE"):
            where = self.expression()
        limit = None
        if self.accept("LIMIT"):
            limit = _parse_long(self.expect_kind(_Kind.NUMBER).text)
        return Select(columns, table, where, limit)

    def result_column(self) -> Expr:
        if self.accept("*"):
            return Star()
        if self.peek().matches("COUNT") and self.tokens[self.position + 1].matches("("):
            self.position += 2
            self.expect("*")
            self.expect(")")
            return CountStar()
        column = self.expression()
        if self.accept("AS"):
            self.name()  # aliases don't show up in the output, so there's nothing to keep
        return column

    # Precedence, loosest first: OR, AND, comparisons.

    def expression(self) -> Expr:
        left = self.and_()
        while self.accept("OR"):
            left = Binary("OR", left, self.and_())
        return left

    def and_(self) -> Expr:
        left = self.comparison()
        while self.accept("AND"):
            left = Binary("AND", left, self.comparison())
        return left

    def comparison(self) -> Expr:
        left = self.primary()
        for operator in ("=", "==", "!=", "<>", "<=", ">=", "<", ">"):
            if self.accept(operator):
                normalized = {"==": "=", "<>": "!="}.get(operator, operator)
                return Binary(normalized, left, self.primary())
        return left

    def primary(self) -> Expr:
        token = self.peek()
        if self.accept("("):
            inner = self.expression()
            self.expect(")")
            return inner
        if self.accept("-"):
            return Literal(-_number(self.expect_kind(_Kind.NUMBER).text))
        if token.kind == _Kind.STRING:
            self.position += 1
            return Literal(token.text)
        if token.kind == _Kind.NUMBER:
            self.position += 1
            return Literal(_number(token.text))
        if self.accept("NULL"):
            return Literal(None)
        column = self.name()
        if self.accept("."):
            column = self.name()  # table.column: there's only ever one table, so drop its name
        return Column(column)

    def create_table(self) -> CreateTable:
        """
        CREATE TABLE name (column type constraints..., table constraints...)
        Constraints are skipped, except to spot the INTEGER PRIMARY KEY.
        """
        self.expect("CREATE")
        if not self.accept("TEMP"):
            self.accept("TEMPORARY")
        self.expect("TABLE")
        self.skip_if_not_exists()
        name = self.qualified_name()
        self.expect("(")

        columns: list[str] = []
        types: list[str] = []
        rowid_alias = -1
        integer_columns: list[str] = []
        while True:
            definition = self.definition_tokens()
            first = definition[0]
            if any(first.matches(word) for word in ("CONSTRAINT", "PRIMARY", "UNIQUE", "CHECK", "FOREIGN")):
                # A table constraint. PRIMARY KEY (x) makes x the rowid, if x is an INTEGER column.
                if first.matches("PRIMARY") and len(definition) == 5 and definition[3].text in integer_columns:
                    rowid_alias = columns.index(definition[3].text)
            else:
                columns.append(first.text)
                types.append(_declared_type(definition))
                integer_type = len(definition) > 1 and definition[1].matches("INTEGER")
                if integer_type:
                    integer_columns.append(first.text)
                for i in range(1, len(definition) - 1):
                    if (
                        integer_type
                        and definition[i].matches("PRIMARY")
                        and definition[i + 1].matches("KEY")
                        and not (i + 2 < len(definition) and definition[i + 2].matches("DESC"))
                    ):
                        rowid_alias = len(columns) - 1
            if not self.accept(","):
                break
        return CreateTable(name, columns, types, rowid_alias)

    def definition_tokens(self) -> list[_Token]:
        """The tokens of one column or constraint definition, up to the comma or bracket that ends it."""
        definition = []
        depth = 0
        while True:
            token = self.peek()
            if token.kind == _Kind.END:
                raise ValueError("CREATE TABLE ended early")
            if depth == 0 and (token.matches(",") or token.matches(")")):
                if not definition:
                    raise ValueError("empty column definition")
                return definition
            if token.matches("("):
                depth += 1
            elif token.matches(")"):
                depth -= 1
            definition.append(token)
            self.position += 1

    def create_index(self) -> CreateIndex:
        """CREATE [UNIQUE] INDEX [IF NOT EXISTS] name ON table (column [COLLATE x] [ASC|DESC], ...)"""
        self.expect("CREATE")
        self.accept("UNIQUE")
        self.expect("INDEX")
        self.skip_if_not_exists()
        name = self.qualified_name()
        self.expect("ON")
        table = self.name()
        self.expect("(")
        columns = []
        while True:
            columns.append(self.name())
            if self.accept("COLLATE"):
                self.name()
            if not self.accept("ASC"):
                self.accept("DESC")
            if not self.accept(","):
                break
        self.expect(")")
        return CreateIndex(name, table, columns, self.accept("WHERE"))

    def skip_if_not_exists(self) -> None:
        if self.accept("IF"):
            self.expect("NOT")
            self.expect("EXISTS")

    def qualified_name(self) -> str:
        """A name, possibly with a schema in front of it, as in main.apples."""
        name = self.name()
        if self.accept("."):
            name = self.name()
        return name

    def peek(self) -> _Token:
        return self.tokens[self.position]

    def accept(self, text: str) -> bool:
        if self.peek().matches(text):
            self.position += 1
            return True
        return False

    def expect(self, text: str) -> None:
        if not self.accept(text):
            raise self.error(f"expected {text.upper()}")

    def expect_kind(self, kind: _Kind) -> _Token:
        token = self.peek()
        if token.kind != kind:
            raise self.error(f"expected a {kind.name.lower()}")
        self.position += 1
        return token

    def name(self) -> str:
        token = self.peek()
        if not token.is_name() and token.kind != _Kind.STRING:
            raise self.error("expected a name")
        self.position += 1
        return token.text

    def finish(self) -> None:
        self.accept(";")
        if self.peek().kind != _Kind.END:
            raise self.error("unexpected text")

    def error(self, message: str) -> ValueError:
        token = self.peek()
        near = "the end" if token.kind == _Kind.END else f'"{token.text}"'
        return ValueError(f"{message} near {near}")


def _declared_type(definition: list[_Token]) -> str:
    """The words after a column's name and before its first constraint, like "VARCHAR ( 20 )"."""
    words = []
    for token in definition[1:]:
        if any(token.matches(word) for word in _COLUMN_CONSTRAINTS):
            break
        words.append(token.text)
    return " ".join(words)


def _parse_long(text: str) -> int:
    number = values.parse_integer(text)
    if number is None:
        raise ValueError(f'For input string: "{text}"')
    return number


def _number(text: str) -> int | float:
    number = values.parse_integer(text)
    if number is None:
        number = values.parse_real(text)
    if number is None:
        raise ValueError(f'For input string: "{text}"')
    return number
