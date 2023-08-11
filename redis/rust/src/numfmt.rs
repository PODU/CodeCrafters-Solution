//! Number formatting that matches what the Java reference prints.

/// Prints a double the way Redis does: no exponent, no trailing ".0", and just
/// enough digits to read back the same number. Geo scores like 3663832614298053
/// have to come out whole, not as 3.663832614298053E15.
pub fn format_number(value: f64) -> String {
    if value.is_infinite() {
        return if value > 0.0 { "inf".to_string() } else { "-inf".to_string() };
    }
    if value.is_nan() {
        return "nan".to_string();
    }
    if value.trunc() == value && value.abs() < 1e17 {
        return (value as i64).to_string();
    }
    // Rust's Display for f64 is the shortest repr that round-trips, in plain notation.
    format!("{}", value)
}

/// Like Java's `String.format("%.Nf", value)`: rounds half-up on the shortest
/// decimal representation of the value.
pub fn format_fixed(value: f64, places: usize) -> String {
    if value.is_nan() {
        return "NaN".to_string();
    }
    if value.is_infinite() {
        return if value > 0.0 { "Infinity".to_string() } else { "-Infinity".to_string() };
    }
    let negative = value.is_sign_negative();
    let text = format!("{}", value.abs());
    let (int_part, frac_part) = match text.find('.') {
        Some(dot) => (&text[..dot], &text[dot + 1..]),
        None => (text.as_str(), ""),
    };

    let mut digits: Vec<u8> = int_part.bytes().collect();
    let frac = frac_part.as_bytes();
    let round_up = frac.len() > places && frac[places] >= b'5';
    for i in 0..places {
        digits.push(if i < frac.len() { frac[i] } else { b'0' });
    }
    if round_up {
        let mut i = digits.len();
        loop {
            if i == 0 {
                digits.insert(0, b'1');
                break;
            }
            i -= 1;
            if digits[i] == b'9' {
                digits[i] = b'0';
            } else {
                digits[i] += 1;
                break;
            }
        }
    }

    let split = digits.len() - places;
    let mut out = String::new();
    if negative {
        out.push('-');
    }
    out.push_str(std::str::from_utf8(&digits[..split]).unwrap_or("0"));
    if places > 0 {
        out.push('.');
        out.push_str(std::str::from_utf8(&digits[split..]).unwrap_or(""));
    }
    out
}
