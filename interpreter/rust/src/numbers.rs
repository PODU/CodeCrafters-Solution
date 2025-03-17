//! Lox has a single number type, an f64, but prints it three different ways
//! depending on where it shows up.

use crate::token::TokenLiteral;

/// For tokens and syntax trees: rounded to six decimals, trailing zeros trimmed,
/// always a decimal point. 42 is 42.0.
pub fn literal(value: f64) -> String {
    if !value.is_finite() {
        return special(value);
    }
    // Rust's fixed-precision formatting is exact and rounds ties to even, like printf("%.6f").
    let fixed = format!("{:.6}", value.abs());
    let trimmed = fixed.trim_end_matches('0');
    let sign = if value < 0.0 { "-" } else { "" };
    if trimmed.ends_with('.') {
        format!("{sign}{trimmed}0")
    } else {
        format!("{sign}{trimmed}")
    }
}

/// For print: the shortest digits that read back as the same f64, never in exponent form. 42 is 42.
pub fn plain(value: f64) -> String {
    if !value.is_finite() {
        return special(value);
    }
    if value == 0.0 {
        let zero = if value.is_sign_negative() { "-0" } else { "0" };
        return zero.to_string();
    }
    let decimal = Decimal::shortest(value);
    let digits = decimal.digits.as_str();
    let count = digits.len() as i32;
    let mut text = String::new();
    if decimal.negative {
        text.push('-');
    }
    if decimal.exponent < 0 {
        text.push_str("0.");
        for _ in 0..(-decimal.exponent - 1) {
            text.push('0');
        }
        text.push_str(digits);
    } else if decimal.exponent + 1 >= count {
        text.push_str(digits);
        for _ in 0..(decimal.exponent + 1 - count) {
            text.push('0');
        }
    } else {
        let split = (decimal.exponent + 1) as usize;
        text.push_str(&digits[..split]);
        text.push('.');
        text.push_str(&digits[split..]);
    }
    text
}

/// For the result of the evaluate command (Go's %v): the same shortest digits,
/// but in exponent form from a million up and below 0.0001, as in 1e+06 or 1e-05.
pub fn compact(value: f64) -> String {
    if !value.is_finite() || value == 0.0 {
        return plain(value);
    }
    let decimal = Decimal::shortest(value);
    if decimal.exponent >= -4 && decimal.exponent < 6 {
        return plain(value);
    }
    let digits = decimal.digits.as_str();
    let mut text = String::new();
    if decimal.negative {
        text.push('-');
    }
    text.push_str(&digits[..1]);
    if digits.len() > 1 {
        text.push('.');
        text.push_str(&digits[1..]);
    }
    text.push('e');
    text.push(if decimal.exponent < 0 { '-' } else { '+' });
    text.push_str(&format!("{:02}", decimal.exponent.abs()));
    text
}

/// What tokenize prints in the literal column: strings bare, numbers as literal(), and null otherwise.
pub fn describe_literal(token_literal: &TokenLiteral) -> String {
    match token_literal {
        TokenLiteral::None => "null".to_string(),
        TokenLiteral::Str(text) => text.to_string(),
        TokenLiteral::Number(value) => literal(*value),
    }
}

fn special(value: f64) -> String {
    if value.is_nan() {
        "NaN".to_string()
    } else if value > 0.0 {
        "+Inf".to_string()
    } else {
        "-Inf".to_string()
    }
}

/// A finite, nonzero number as sign, shortest round-trip digits, and the decimal
/// exponent of the first digit: 1234.5 is ("12345", 3).
struct Decimal {
    negative: bool,
    digits: String,
    exponent: i32,
}

impl Decimal {
    fn shortest(value: f64) -> Decimal {
        // {:e} without a precision gives the shortest round-trip digits, like "1.2345e3" or "1e-7".
        let text = format!("{:e}", value.abs());
        let (mantissa, exponent) = text.split_once('e').unwrap_or((text.as_str(), "0"));
        let digits: String = mantissa.chars().filter(|c| *c != '.').collect();
        Decimal {
            negative: value.is_sign_negative(),
            digits,
            exponent: exponent.parse().unwrap_or(0),
        }
    }
}
