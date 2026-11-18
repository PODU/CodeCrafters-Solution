//! A small hand-written SQL parser. It knows SELECT ... FROM ... WHERE ... LIMIT,
//! plus enough of CREATE TABLE and CREATE INDEX to read the schema.

use crate::values::Value;
use crate::{Error, Result};

#[derive(Clone)]
pub enum Expr {
    Column(String),
    Literal(Value),
    Binary(Operator, Box<Expr>, Box<Expr>),
    CountStar,
    Star,
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub enum Operator {
    Or,
    And,
    Eq,
    Ne,
    Lt,
    Le,
    Gt,
    Ge,
}

pub struct Select {
    pub columns: Vec<Expr>,
    pub table: String,
    pub where_clause: Option<Expr>,
    pub limit: Option<i64>,
}

/// The columns of a table, in the order they're stored, with their declared
/// types ("" if none). `rowid_alias` is the INTEGER PRIMARY KEY column, if any.
/// That column is stored as NULL, because its real value is the rowid.
///
/// A WITHOUT ROWID table has no rowid. Its rows are stored with the primary key
/// columns first, then the rest in table order, so `record_positions[i]` says
/// where column i sits in a stored row.
pub struct CreateTable {
    pub columns: Vec<String>,
    types: Vec<String>,
    pub rowid_alias: Option<usize>,
    pub without_rowid: bool,
    record_positions: Vec<usize>,
}

impl CreateTable {
    pub fn column_index(&self, name: &str) -> Option<usize> {
        self.columns.iter().position(|column| column.eq_ignore_ascii_case(name))
    }

    /// Where column i is in a row as stored on disk.
    pub fn record_position(&self, column: usize) -> usize {
        self.record_positions[column]
    }

    /// SQLite stores a whole-number REAL as an integer to save space, and
    /// turns it back into a REAL when reading. A column has REAL affinity
    /// when its type mentions REAL, FLOA or DOUB, and not INT.
    /// https://www.sqlite.org/datatype3.html#determination_of_column_affinity
    pub fn is_real(&self, column: usize) -> bool {
        let declared = self.types[column].to_ascii_uppercase();
        let has = |part: &str| declared.contains(part);
        if ["INT", "CHAR", "CLOB", "TEXT", "BLOB"].into_iter().any(has) {
            return false;
        }
        ["REAL", "FLOA", "DOUB"].into_iter().any(has)
    }
}

/// `partial` means the index has a WHERE clause of its own, so it only covers some rows.
pub struct CreateIndex {
    pub columns: Vec<String>,
    pub partial: bool,
}

pub fn parse_select(sql: &str) -> Result<Select> {
    let mut parser = Parser::new(sql)?;
    let select = parser.select()?;
    parser.finish()?;
    Ok(select)
}

pub fn parse_create_table(sql: &str) -> Result<CreateTable> {
    Parser::new(sql)?.create_table()
}

pub fn parse_create_index(sql: &str) -> Result<CreateIndex> {
    Parser::new(sql)?.create_index()
}

/// Word is a keyword or a bare name, Quoted a name in "", `` or [] quotes,
/// and Text a string in '' quotes.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Kind {
    Word,
    Quoted,
    Text,
    Number,
    Symbol,
    End,
}

#[derive(Clone)]
struct Token {
    kind: Kind,
    text: String,
}

impl Token {
    fn is(&self, keyword: &str) -> bool {
        matches!(self.kind, Kind::Word | Kind::Symbol) && self.text.eq_ignore_ascii_case(keyword)
    }

    fn is_name(&self) -> bool {
        matches!(self.kind, Kind::Word | Kind::Quoted)
    }
}

fn tokenize(sql: &str) -> Result<Vec<Token>> {
    let chars: Vec<char> = sql.chars().collect();
    let token = |kind, text: &[char]| Token { kind, text: text.iter().collect() };
    let mut tokens = Vec::new();
    let mut i = 0;
    while i < chars.len() {
        let c = chars[i];
        let next = chars.get(i + 1).copied();
        if c.is_whitespace() {
            i += 1;
        } else if c == '-' && next == Some('-') {
            i = chars[i..].iter().position(|&d| d == '\n').map_or(chars.len(), |end| i + end);
        } else if matches!(c, '\'' | '"' | '`' | '[') {
            let close = if c == '[' { ']' } else { c };
            let mut text = String::new();
            i += 1;
            loop {
                let Some(&d) = chars.get(i) else {
                    return Err(Error::new(format!("unterminated {c} in: {sql}")));
                };
                i += 1;
                if d == close {
                    // A doubled quote stands for one quote character.
                    if close != ']' && chars.get(i) == Some(&close) {
                        text.push(close);
                        i += 1;
                        continue;
                    }
                    break;
                }
                text.push(d);
            }
            let kind = if c == '\'' { Kind::Text } else { Kind::Quoted };
            tokens.push(Token { kind, text });
        } else if c.is_ascii_digit() || (c == '.' && next.is_some_and(|d| d.is_ascii_digit())) {
            let start = i;
            while i < chars.len() && (chars[i].is_alphanumeric() || chars[i] == '.') {
                i += 1;
            }
            tokens.push(token(Kind::Number, &chars[start..i]));
        } else if c.is_alphabetic() || c == '_' {
            let start = i;
            while i < chars.len() && (chars[i].is_alphanumeric() || chars[i] == '_' || chars[i] == '$') {
                i += 1;
            }
            tokens.push(token(Kind::Word, &chars[start..i]));
        } else {
            let two = &chars[i..chars.len().min(i + 2)];
            if matches!(two, ['<', '='] | ['>', '='] | ['<', '>'] | ['!', '='] | ['=', '=']) {
                tokens.push(token(Kind::Symbol, two));
                i += 2;
            } else {
                tokens.push(token(Kind::Symbol, &chars[i..=i]));
                i += 1;
            }
        }
    }
    tokens.push(Token { kind: Kind::End, text: String::new() });
    Ok(tokens)
}

const COMPARISONS: [(&str, Operator); 8] = [
    ("=", Operator::Eq),
    ("==", Operator::Eq),
    ("!=", Operator::Ne),
    ("<>", Operator::Ne),
    ("<=", Operator::Le),
    (">=", Operator::Ge),
    ("<", Operator::Lt),
    (">", Operator::Gt),
];

const COLUMN_CONSTRAINTS: [&str; 11] = [
    "CONSTRAINT", "PRIMARY", "NOT", "NULL", "UNIQUE", "CHECK", "DEFAULT", "COLLATE", "REFERENCES", "GENERATED", "AS",
];

struct Parser {
    tokens: Vec<Token>,
    position: usize,
}

impl Parser {
    fn new(sql: &str) -> Result<Parser> {
        Ok(Parser { tokens: tokenize(sql)?, position: 0 })
    }

    fn select(&mut self) -> Result<Select> {
        self.expect("SELECT")?;
        let mut columns = vec![self.result_column()?];
        while self.accept(",") {
            columns.push(self.result_column()?);
        }
        self.expect("FROM")?;
        let table = self.name()?;

        let where_clause = if self.accept("WHERE") { Some(self.expression()?) } else { None };
        let limit = if self.accept("LIMIT") {
            let text = self.expect_number()?;
            Some(text.parse().map_err(|_| Error::new(format!("bad LIMIT: {text}")))?)
        } else {
            None
        };
        Ok(Select { columns, table, where_clause, limit })
    }

    fn result_column(&mut self) -> Result<Expr> {
        if self.accept("*") {
            return Ok(Expr::Star);
        }
        if self.peek().is("COUNT") && self.tokens[self.position + 1].is("(") {
            self.position += 2;
            self.expect("*")?;
            self.expect(")")?;
            return Ok(Expr::CountStar);
        }
        let column = self.expression()?;
        if self.accept("AS") {
            self.name()?; // aliases don't show up in the output, so there's nothing to keep
        }
        Ok(column)
    }

    // Precedence, loosest first: OR, AND, comparisons.

    fn expression(&mut self) -> Result<Expr> {
        let mut left = self.and()?;
        while self.accept("OR") {
            left = Expr::Binary(Operator::Or, Box::new(left), Box::new(self.and()?));
        }
        Ok(left)
    }

    fn and(&mut self) -> Result<Expr> {
        let mut left = self.comparison()?;
        while self.accept("AND") {
            left = Expr::Binary(Operator::And, Box::new(left), Box::new(self.comparison()?));
        }
        Ok(left)
    }

    fn comparison(&mut self) -> Result<Expr> {
        let left = self.primary()?;
        for (symbol, operator) in COMPARISONS {
            if self.accept(symbol) {
                return Ok(Expr::Binary(operator, Box::new(left), Box::new(self.primary()?)));
            }
        }
        Ok(left)
    }

    fn primary(&mut self) -> Result<Expr> {
        if self.accept("(") {
            let inner = self.expression()?;
            self.expect(")")?;
            return Ok(inner);
        }
        if self.accept("-") {
            let number = number(&self.expect_number()?)?;
            return Ok(Expr::Literal(negate(number)));
        }
        let kind = self.peek().kind;
        match kind {
            Kind::Text => return Ok(Expr::Literal(Value::Text(self.advance().text))),
            Kind::Number => return Ok(Expr::Literal(number(&self.advance().text)?)),
            _ => {}
        }
        if self.accept("NULL") {
            return Ok(Expr::Literal(Value::Null));
        }
        let mut column = self.name()?;
        if self.accept(".") {
            column = self.name()?; // table.column: there's only ever one table, so drop its name
        }
        Ok(Expr::Column(column))
    }

    /// CREATE TABLE name (column type constraints..., table constraints...)
    /// Constraints are skipped, except to spot the INTEGER PRIMARY KEY.
    fn create_table(&mut self) -> Result<CreateTable> {
        self.expect("CREATE")?;
        if !self.accept("TEMP") {
            self.accept("TEMPORARY");
        }
        self.expect("TABLE")?;
        self.skip_if_not_exists()?;
        self.qualified_name()?;
        self.expect("(")?;

        let mut columns: Vec<String> = Vec::new();
        let mut types = Vec::new();
        let mut rowid_alias = None;
        let mut integer_columns: Vec<String> = Vec::new();
        let mut primary_key: Vec<String> = Vec::new();
        loop {
            let definition = self.definition_tokens()?;
            let first = &definition[0];
            if ["CONSTRAINT", "PRIMARY", "UNIQUE", "CHECK", "FOREIGN"].iter().any(|keyword| first.is(keyword)) {
                // A table constraint. PRIMARY KEY (x) makes x the rowid, if x is an INTEGER column.
                if first.is("PRIMARY") && definition.len() == 5 && integer_columns.contains(&definition[3].text) {
                    rowid_alias = columns.iter().position(|column| *column == definition[3].text);
                }
                if let Some(start) = definition.iter().position(|token| token.is("PRIMARY")) {
                    primary_key = key_columns(&definition[start..]);
                }
            } else {
                columns.push(first.text.clone());
                types.push(declared_type(&definition));
                let integer_type = definition.len() > 1 && definition[1].is("INTEGER");
                if integer_type {
                    integer_columns.push(first.text.clone());
                }
                for i in 1..definition.len() - 1 {
                    if definition[i].is("PRIMARY") && definition[i + 1].is("KEY") {
                        primary_key = vec![first.text.clone()];
                    }
                    if integer_type
                        && definition[i].is("PRIMARY")
                        && definition[i + 1].is("KEY")
                        && !definition.get(i + 2).is_some_and(|token| token.is("DESC"))
                    {
                        rowid_alias = Some(columns.len() - 1);
                    }
                }
            }
            if !self.accept(",") {
                break;
            }
        }
        self.expect(")")?;

        // Table options, like WITHOUT ROWID or STRICT, come after the bracket.
        let mut without_rowid = false;
        while self.peek().kind != Kind::End {
            if self.accept("WITHOUT") {
                without_rowid |= self.accept("ROWID");
            } else {
                self.advance();
            }
        }

        let mut record_positions: Vec<usize> = (0..columns.len()).collect();
        if without_rowid {
            rowid_alias = None;
            let find = |name: &String| columns.iter().position(|column| column.eq_ignore_ascii_case(name));
            let mut order: Vec<usize> = Vec::new();
            for column in primary_key.iter().filter_map(find).chain(0..columns.len()) {
                if !order.contains(&column) {
                    order.push(column);
                }
            }
            for (position, &column) in order.iter().enumerate() {
                record_positions[column] = position;
            }
        }
        Ok(CreateTable { columns, types, rowid_alias, without_rowid, record_positions })
    }

    /// The tokens of one column or constraint definition, up to the comma or bracket that ends it.
    fn definition_tokens(&mut self) -> Result<Vec<Token>> {
        let mut definition = Vec::new();
        let mut depth = 0;
        loop {
            let token = self.peek();
            if token.kind == Kind::End {
                return Err(Error::new("CREATE TABLE ended early"));
            }
            if depth == 0 && (token.is(",") || token.is(")")) {
                if definition.is_empty() {
                    return Err(Error::new("empty column definition"));
                }
                return Ok(definition);
            }
            if token.is("(") {
                depth += 1;
            } else if token.is(")") {
                depth -= 1;
            }
            definition.push(self.advance());
        }
    }

    /// CREATE [UNIQUE] INDEX [IF NOT EXISTS] name ON table (column [COLLATE x] [ASC|DESC], ...)
    fn create_index(&mut self) -> Result<CreateIndex> {
        self.expect("CREATE")?;
        self.accept("UNIQUE");
        self.expect("INDEX")?;
        self.skip_if_not_exists()?;
        self.qualified_name()?;
        self.expect("ON")?;
        self.name()?;
        self.expect("(")?;
        let mut columns = Vec::new();
        loop {
            columns.push(self.name()?);
            if self.accept("COLLATE") {
                self.name()?;
            }
            if !self.accept("ASC") {
                self.accept("DESC");
            }
            if !self.accept(",") {
                break;
            }
        }
        self.expect(")")?;
        Ok(CreateIndex { columns, partial: self.accept("WHERE") })
    }

    fn skip_if_not_exists(&mut self) -> Result<()> {
        if self.accept("IF") {
            self.expect("NOT")?;
            self.expect("EXISTS")?;
        }
        Ok(())
    }

    /// A name, possibly with a schema in front of it, as in main.apples.
    fn qualified_name(&mut self) -> Result<String> {
        let mut name = self.name()?;
        if self.accept(".") {
            name = self.name()?;
        }
        Ok(name)
    }

    fn peek(&self) -> &Token {
        &self.tokens[self.position]
    }

    fn advance(&mut self) -> Token {
        let token = self.tokens[self.position].clone();
        self.position += 1;
        token
    }

    fn accept(&mut self, text: &str) -> bool {
        if self.peek().is(text) {
            self.position += 1;
            return true;
        }
        false
    }

    fn expect(&mut self, text: &str) -> Result<()> {
        if self.accept(text) {
            return Ok(());
        }
        Err(self.error(&format!("expected {}", text.to_ascii_uppercase())))
    }

    fn expect_number(&mut self) -> Result<String> {
        if self.peek().kind != Kind::Number {
            return Err(self.error("expected a number"));
        }
        Ok(self.advance().text)
    }

    fn name(&mut self) -> Result<String> {
        let token = self.peek();
        if !token.is_name() && token.kind != Kind::Text {
            return Err(self.error("expected a name"));
        }
        Ok(self.advance().text)
    }

    fn finish(&mut self) -> Result<()> {
        self.accept(";");
        if self.peek().kind != Kind::End {
            return Err(self.error("unexpected text"));
        }
        Ok(())
    }

    fn error(&self, message: &str) -> Error {
        let token = self.peek();
        let near = if token.kind == Kind::End { "the end".to_string() } else { format!("\"{}\"", token.text) };
        Error::new(format!("{message} near {near}"))
    }
}

/// The column names in "PRIMARY KEY (a COLLATE x DESC, b)": each name that
/// comes straight after the opening bracket or a comma.
fn key_columns(constraint: &[Token]) -> Vec<String> {
    let Some(open) = constraint.iter().position(|token| token.is("(")) else {
        return Vec::new();
    };
    let mut names = Vec::new();
    let mut depth = 0;
    for (i, token) in constraint.iter().enumerate().skip(open) {
        if token.is("(") {
            depth += 1;
        } else if token.is(")") {
            depth -= 1;
            if depth == 0 {
                break;
            }
        } else if depth == 1 && token.is_name() && (constraint[i - 1].is("(") || constraint[i - 1].is(",")) {
            names.push(token.text.clone());
        }
    }
    names
}

/// The words after a column's name and before its first constraint, like "VARCHAR ( 20 )".
fn declared_type(definition: &[Token]) -> String {
    definition[1..]
        .iter()
        .take_while(|token| !COLUMN_CONSTRAINTS.iter().any(|keyword| token.is(keyword)))
        .map(|token| token.text.as_str())
        .collect::<Vec<_>>()
        .join(" ")
}

fn number(text: &str) -> Result<Value> {
    if let Ok(integer) = text.parse() {
        return Ok(Value::Integer(integer));
    }
    text.parse()
        .map(Value::Real)
        .map_err(|_| Error::new(format!("bad number: {text}")))
}

fn negate(number: Value) -> Value {
    match number {
        Value::Integer(n) => Value::Integer(-n),
        Value::Real(r) => Value::Real(-r),
        other => other,
    }
}
