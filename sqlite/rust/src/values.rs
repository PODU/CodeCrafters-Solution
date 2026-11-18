//! Column values, and how to compare and print them.

use std::cmp::Ordering;

#[derive(Clone)]
pub enum Value {
    Null,
    Integer(i64),
    Real(f64),
    Text(String),
    Blob(Vec<u8>),
}

/// SQLite's sort order: NULL, then numbers, then text, then blobs. Text
/// compares byte by byte as UTF-8, which is the default BINARY collation.
pub fn compare(a: &Value, b: &Value) -> Ordering {
    let (class_a, class_b) = (sort_class(a), sort_class(b));
    if class_a != class_b {
        return class_a.cmp(&class_b);
    }
    match (a, b) {
        (Value::Integer(x), Value::Integer(y)) => x.cmp(y),
        (Value::Integer(x), Value::Real(y)) => (*x as f64).total_cmp(y),
        (Value::Real(x), Value::Integer(y)) => x.total_cmp(&(*y as f64)),
        (Value::Real(x), Value::Real(y)) => x.total_cmp(y),
        (Value::Text(x), Value::Text(y)) => x.as_bytes().cmp(y.as_bytes()),
        (Value::Blob(x), Value::Blob(y)) => x.cmp(y),
        _ => Ordering::Equal, // both NULL
    }
}

fn sort_class(value: &Value) -> u8 {
    match value {
        Value::Null => 0,
        Value::Integer(_) | Value::Real(_) => 1,
        Value::Text(_) => 2,
        Value::Blob(_) => 3,
    }
}

/// Comparison for WHERE. Like SQLite comparing a text column with a number,
/// text that looks like a number is compared as one.
pub fn compare_loosely(a: &Value, b: &Value) -> Ordering {
    match (a, b) {
        (Value::Integer(_) | Value::Real(_), Value::Text(text)) => match as_number(text) {
            Some(number) => compare(a, &number),
            None => compare(a, b),
        },
        (Value::Text(text), Value::Integer(_) | Value::Real(_)) => match as_number(text) {
            Some(number) => compare(&number, b),
            None => compare(a, b),
        },
        _ => compare(a, b),
    }
}

fn as_number(text: &str) -> Option<Value> {
    let text = text.trim();
    text.parse()
        .map(Value::Integer)
        .or_else(|_| text.parse().map(Value::Real))
        .ok()
}

/// As the sqlite3 shell prints it: NULL as nothing at all.
pub fn format(value: &Value) -> String {
    match value {
        Value::Null => String::new(),
        Value::Integer(n) => n.to_string(),
        Value::Real(r) => format_real(*r),
        Value::Text(text) => text.clone(),
        Value::Blob(blob) => String::from_utf8_lossy(blob).into_owned(),
    }
}

/// Prints a REAL the way SQLite does, with printf's "%!.15g": 15 significant
/// digits, trailing zeros dropped, but always at least one digit after the
/// point. An exponent is used below 1e-4 and from 1e15 up, written like
/// "1.0e+20" or "1.5e-05".
fn format_real(r: f64) -> String {
    if r.is_infinite() {
        return (if r > 0.0 { "Inf" } else { "-Inf" }).to_string();
    }
    if r.is_nan() {
        return String::new(); // SQLite stores NaN as NULL
    }
    if r == 0.0 {
        return "0.0".to_string(); // -0.0 too
    }
    let sign = if r < 0.0 { "-" } else { "" };
    let magnitude = r.abs();

    // Rounding to 15 digits first gives the exponent printf decides with.
    let scientific = format!("{magnitude:.14e}");
    let (mantissa, exponent) = scientific.split_once('e').unwrap_or((scientific.as_str(), "0"));
    let exponent: i32 = exponent.parse().unwrap_or(0);
    if !(-4..15).contains(&exponent) {
        let mantissa = trim_zeros(mantissa.to_string());
        let exponent_sign = if exponent < 0 { '-' } else { '+' };
        return format!("{sign}{mantissa}e{exponent_sign}{:02}", exponent.unsigned_abs());
    }
    let decimals = (14 - exponent) as usize;
    format!("{sign}{}", trim_zeros(format!("{magnitude:.decimals$}")))
}

/// "1.500" becomes "1.5", and "2.000" or "2" becomes "2.0".
fn trim_zeros(mut number: String) -> String {
    if !number.contains('.') {
        number.push_str(".0");
        return number;
    }
    while number.ends_with('0') {
        number.pop();
    }
    if number.ends_with('.') {
        number.push('0');
    }
    number
}
