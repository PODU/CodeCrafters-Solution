//! Runs a SELECT against one table, using an index when the WHERE clause allows it.

use std::io::Write;

use crate::btree::{BTree, RowVisitor};
use crate::database::{Database, SchemaEntry};
use crate::sql::{self, CreateTable, Expr, Operator, Select};
use crate::values::{self, Value};
use crate::{Error, Result, records};

pub struct Query<'a> {
    database: &'a Database,
    btree: BTree<'a>,
}

impl<'a> Query<'a> {
    pub fn new(database: &'a Database) -> Self {
        Query { database, btree: BTree::new(database) }
    }

    pub fn run(&self, select: &Select, out: &mut impl Write) -> Result<()> {
        let schema = self.database.schema()?;
        let table = schema
            .iter()
            .find(|entry| entry.entry_type == "table" && entry.table_name.eq_ignore_ascii_case(&select.table))
            .ok_or_else(|| Error::new(format!("no such table: {}", select.table)))?;
        let definition = sql::parse_create_table(table.sql.as_deref().unwrap_or_default())?;

        let columns = expand_star(&select.columns, &definition);
        for column in &columns {
            check_columns(column, &definition)?;
        }
        let condition = select.where_clause.as_ref();
        if let Some(condition) = condition {
            check_columns(condition, &definition)?;
        }

        // COUNT(*) on its own: no need to look at the rows themselves.
        let counting = columns.iter().any(|column| matches!(column, Expr::CountStar));
        if counting && columns.len() > 1 {
            return Err(Error::new("COUNT(*) can't be mixed with other columns here"));
        }
        if counting && condition.is_none() {
            writeln!(out, "{}", self.btree.count_rows(table.root_page)?)?;
            return Ok(());
        }

        let mut count = 0;
        let limit = select.limit.unwrap_or(i64::MAX);
        let mut output = String::new();
        let text_encoding = self.database.text_encoding;
        self.for_each_candidate(&schema, table, &definition, condition, &mut |rowid, payload| {
            if count >= limit {
                return Ok(());
            }
            let row = Row { rowid, values: records::decode(payload, text_encoding)?, definition: &definition };
            if let Some(condition) = condition
                && !is_true(&evaluate(condition, &row))
            {
                return Ok(());
            }
            count += 1;
            if !counting {
                let line: Vec<String> = columns.iter().map(|column| values::format(&evaluate(column, &row))).collect();
                output.push_str(&line.join("|"));
                output.push('\n');
            }
            Ok(())
        })?;
        if counting {
            writeln!(out, "{count}")?;
        } else {
            out.write_all(output.as_bytes())?;
        }
        Ok(())
    }

    /// Visits the rows that might match. With an index on a column the WHERE
    /// clause pins to one value, that's only the rows the index points at.
    /// Otherwise it's every row in the table.
    fn for_each_candidate(
        &self,
        schema: &[SchemaEntry],
        table: &SchemaEntry,
        definition: &CreateTable,
        condition: Option<&Expr>,
        visitor: &mut RowVisitor,
    ) -> Result<()> {
        // A WITHOUT ROWID table is an index b-tree holding whole rows. Its other
        // indexes point at primary keys rather than rowids, so they aren't used.
        if definition.without_rowid {
            return self.btree.scan_index(table.root_page, visitor);
        }
        for entry in schema {
            // Indexes without SQL are SQLite's own, for UNIQUE constraints.
            let Some(statement) = &entry.sql else { continue };
            if entry.entry_type != "index" || !entry.table_name.eq_ignore_ascii_case(&table.table_name) {
                continue;
            }
            let Ok(index) = sql::parse_create_index(statement) else {
                continue; // an index on an expression, which the parser doesn't follow
            };
            let Some(key) = condition
                .filter(|_| !index.partial)
                .and_then(|condition| equality_key(condition, &index.columns[0]))
            else {
                continue;
            };

            let mut rowids = Vec::new();
            self.btree.search_index(entry.root_page, &Value::Text(key.to_string()), &mut rowids)?;
            for rowid in rowids {
                if let Some(payload) = self.btree.find_row(table.root_page, rowid)? {
                    visitor(rowid, &payload)?;
                }
            }
            return Ok(());
        }
        self.btree.scan_table(table.root_page, visitor)
    }
}

/// If every matching row must have column = some literal, returns that literal.
/// That holds for "column = literal" on its own, or as one side of an AND.
fn equality_key<'e>(condition: &'e Expr, column: &str) -> Option<&'e str> {
    let Expr::Binary(operator, left, right) = condition else {
        return None;
    };
    match operator {
        Operator::And => equality_key(left, column).or_else(|| equality_key(right, column)),
        // Text keys only: the index stores numbers and text differently, and a
        // numeric literal against a text column would need type conversions.
        Operator::Eq => match (&**left, &**right) {
            (Expr::Column(name), Expr::Literal(Value::Text(value)))
            | (Expr::Literal(Value::Text(value)), Expr::Column(name))
                if name.eq_ignore_ascii_case(column) =>
            {
                Some(value.as_str())
            }
            _ => None,
        },
        _ => None,
    }
}

fn expand_star(columns: &[Expr], definition: &CreateTable) -> Vec<Expr> {
    let mut expanded = Vec::new();
    for column in columns {
        if let Expr::Star = column {
            expanded.extend(definition.columns.iter().map(|name| Expr::Column(name.clone())));
        } else {
            expanded.push(column.clone());
        }
    }
    expanded
}

fn check_columns(expr: &Expr, definition: &CreateTable) -> Result<()> {
    match expr {
        Expr::Column(name)
            if definition.column_index(name).is_none() && (definition.without_rowid || !is_rowid_name(name)) =>
        {
            Err(Error::new(format!("no such column: {name}")))
        }
        Expr::Binary(_, left, right) => {
            check_columns(left, definition)?;
            check_columns(right, definition)
        }
        _ => Ok(()),
    }
}

fn is_rowid_name(name: &str) -> bool {
    ["rowid", "oid", "_rowid_"].iter().any(|rowid| name.eq_ignore_ascii_case(rowid))
}

/// One decoded row, with the INTEGER PRIMARY KEY column filled in from the rowid.
struct Row<'d> {
    rowid: i64,
    values: Vec<Value>,
    definition: &'d CreateTable,
}

impl Row<'_> {
    fn get(&self, name: &str) -> Value {
        let Some(index) = self.definition.column_index(name) else {
            return Value::Integer(self.rowid); // check_columns already made sure this is rowid, oid or _rowid_
        };
        if Some(index) == self.definition.rowid_alias {
            return Value::Integer(self.rowid);
        }
        // Rows written before an ALTER TABLE ADD COLUMN are short the new columns.
        match self.values.get(self.definition.record_position(index)) {
            Some(&Value::Integer(whole)) if self.definition.is_real(index) => Value::Real(whole as f64),
            Some(value) => value.clone(),
            None => Value::Null,
        }
    }
}

/// Booleans come out as 1, 0 or NULL (unknown), as in SQL.
fn evaluate(expr: &Expr, row: &Row) -> Value {
    match expr {
        Expr::Column(name) => row.get(name),
        Expr::Literal(value) => value.clone(),
        Expr::Binary(Operator::And, left, right) => {
            let a = evaluate(left, row);
            if !matches!(a, Value::Null) && !is_true(&a) {
                return Value::Integer(0);
            }
            let b = evaluate(right, row);
            if !matches!(b, Value::Null) && !is_true(&b) {
                return Value::Integer(0);
            }
            if matches!(a, Value::Null) || matches!(b, Value::Null) { Value::Null } else { Value::Integer(1) }
        }
        Expr::Binary(Operator::Or, left, right) => {
            let a = evaluate(left, row);
            if is_true(&a) {
                return Value::Integer(1);
            }
            let b = evaluate(right, row);
            if is_true(&b) {
                return Value::Integer(1);
            }
            if matches!(a, Value::Null) || matches!(b, Value::Null) { Value::Null } else { Value::Integer(0) }
        }
        Expr::Binary(operator, left, right) => compare(*operator, &evaluate(left, row), &evaluate(right, row)),
        Expr::CountStar | Expr::Star => unreachable!("COUNT(*) and * are dealt with before any row is read"),
    }
}

fn compare(operator: Operator, a: &Value, b: &Value) -> Value {
    if matches!(a, Value::Null) || matches!(b, Value::Null) {
        return Value::Null; // anything compared with NULL is unknown
    }
    let ordering = values::compare_loosely(a, b);
    let result = match operator {
        Operator::Eq => ordering.is_eq(),
        Operator::Ne => ordering.is_ne(),
        Operator::Lt => ordering.is_lt(),
        Operator::Le => ordering.is_le(),
        Operator::Gt => ordering.is_gt(),
        Operator::Ge => ordering.is_ge(),
        Operator::And | Operator::Or => unreachable!("AND and OR are handled in evaluate"),
    };
    Value::Integer(i64::from(result))
}

fn is_true(value: &Value) -> bool {
    match value {
        Value::Integer(n) => *n != 0,
        Value::Real(r) => *r != 0.0,
        Value::Text(text) => text.trim().parse::<f64>().is_ok_and(|n| n != 0.0),
        Value::Null | Value::Blob(_) => false,
    }
}
