mod btree;
mod cursor;
mod database;
mod page;
mod query;
mod records;
mod sql;
mod values;

use std::env;
use std::fmt;
use std::io::{self, BufWriter, Write};
use std::path::Path;
use std::process;

use database::Database;
use query::Query;

/// Anything that stops a command: a file that can't be read, SQL that can't be
/// parsed, or a query that doesn't fit the schema, like a table that doesn't exist.
#[derive(Debug)]
pub struct Error(String);

impl Error {
    pub fn new(message: impl Into<String>) -> Self {
        Error(message.into())
    }
}

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}

impl std::error::Error for Error {}

impl From<io::Error> for Error {
    fn from(error: io::Error) -> Self {
        Error(error.to_string())
    }
}

pub type Result<T> = std::result::Result<T, Error>;

/// ./your_program.sh <database path> <command>
fn main() {
    let args: Vec<_> = env::args_os().skip(1).collect();
    if args.len() < 2 {
        eprintln!("usage: ./your_program.sh <database path> <command>");
        process::exit(1);
    }

    // Lines end in "\n" even on Windows, the way the sqlite3 shell prints them.
    let mut out = BufWriter::new(io::stdout().lock());
    let result = run(Path::new(&args[0]), args[1].to_string_lossy().trim(), &mut out);
    let flushed = out.flush();
    if let Err(e) = result.and(flushed.map_err(Error::from)) {
        eprintln!("Error: {e}");
        process::exit(1);
    }
}

fn run(path: &Path, command: &str, out: &mut impl Write) -> Result<()> {
    let database = Database::open(path)?;
    match command {
        ".dbinfo" => dbinfo(&database, out),
        ".tables" => tables(&database, out),
        _ if command.starts_with('.') => Err(Error::new(format!("unknown command: {command}"))),
        _ => Query::new(&database).run(&sql::parse_select(command)?, out),
    }
}

fn dbinfo(database: &Database, out: &mut impl Write) -> Result<()> {
    let tables = database.schema()?.iter().filter(|entry| entry.entry_type == "table").count();
    writeln!(out, "database page size: {}", database.page_size)?;
    writeln!(out, "number of tables: {tables}")?;
    Ok(())
}

/// Like the sqlite3 shell: sorted, and without SQLite's own sqlite_ tables.
fn tables(database: &Database, out: &mut impl Write) -> Result<()> {
    let mut names: Vec<String> = database
        .schema()?
        .into_iter()
        .filter(|entry| entry.entry_type == "table" && !entry.name.starts_with("sqlite_"))
        .map(|entry| entry.name)
        .collect();
    names.sort();
    writeln!(out, "{}", names.join(" "))?;
    Ok(())
}
