//! Plain string keys, plus the commands that work on any key.

use crate::db::{now_millis, Value};
use crate::error::{arg, int_arg, parse_i64, upper, CmdError, CmdResult};
use crate::resp;
use crate::server::State;

pub fn set(st: &mut State, args: &[Vec<u8>]) -> CmdResult {
    let key = arg(args, 1)?;
    let mut deadline: Option<i64> = None;
    let mut i = 3;
    while i < args.len() {
        match upper(&args[i]).as_str() {
            "EX" => {
                i += 1;
                let seconds = int_arg(args, i)?;
                deadline = Some(now_millis().wrapping_add(seconds.wrapping_mul(1000)));
            }
            "PX" => {
                i += 1;
                let millis = int_arg(args, i)?;
                deadline = Some(now_millis().wrapping_add(millis));
            }
            _ => return Err(CmdError::msg("ERR syntax error")),
        }
        i += 1;
    }
    let value = arg(args, 2)?.to_vec();
    st.db.put(key, Value::Str(value));
    st.db.expire_at(key, deadline);
    Ok(Some(resp::ok()))
}

pub fn get(st: &mut State, args: &[Vec<u8>]) -> CmdResult {
    let key = arg(args, 1)?;
    let value = st.db.get_str(key)?;
    Ok(Some(resp::bulk_opt(value.map(|v| v.as_slice()))))
}

pub fn del(st: &mut State, args: &[Vec<u8>]) -> CmdResult {
    if args.len() < 2 {
        return Err(CmdError::WrongArgs);
    }
    let mut removed = 0;
    for key in &args[1..] {
        if st.db.remove(key) {
            removed += 1;
        }
    }
    Ok(Some(resp::integer(removed)))
}

pub fn incr(st: &mut State, args: &[Vec<u8>]) -> CmdResult {
    let key = arg(args, 1)?;
    let current = match st.db.get_str(key)? {
        None => Some(0),
        Some(text) => parse_i64(text),
    };
    let value = match current.and_then(|c| c.checked_add(1)) {
        Some(v) => v,
        None => return Err(CmdError::msg("ERR value is not an integer or out of range")),
    };
    st.db.put(key, Value::Str(value.to_string().into_bytes()));
    Ok(Some(resp::integer(value)))
}

pub fn type_of(st: &mut State, args: &[Vec<u8>]) -> CmdResult {
    let key = arg(args, 1)?;
    Ok(Some(resp::simple(st.db.type_of(key))))
}

pub fn keys(st: &mut State, args: &[Vec<u8>]) -> CmdResult {
    let pattern = Glob::compile(arg(args, 1)?);
    let matches: Vec<Vec<u8>> = st.db.keys().into_iter().filter(|k| pattern.matches(k)).collect();
    Ok(Some(resp::bulk_array(&matches)))
}

/// One piece of a Redis glob pattern.
enum Token {
    /// `*`: any run of bytes, including none.
    Any,
    /// `?`: exactly one byte.
    One,
    Literal(u8),
    /// `[...]`: one byte from a set of inclusive ranges (a single byte is a range of one).
    Set(Vec<(u8, u8)>),
}

/// Redis patterns: * for anything, ? for one byte, [abc] or [a-z] for a set, \ to escape.
struct Glob {
    tokens: Vec<Token>,
}

impl Glob {
    fn compile(pattern: &[u8]) -> Glob {
        let mut tokens = Vec::new();
        let mut i = 0;
        while i < pattern.len() {
            let c = pattern[i];
            match c {
                b'*' => tokens.push(Token::Any),
                b'?' => tokens.push(Token::One),
                b'[' => {
                    let close = pattern[i + 1..].iter().position(|&b| b == b']').map(|p| p + i + 1);
                    match close {
                        None => tokens.push(Token::Literal(b'[')),
                        Some(close) => {
                            let set = &pattern[i + 1..close];
                            let mut ranges = Vec::new();
                            let mut j = 0;
                            while j < set.len() {
                                if j + 2 < set.len() && set[j + 1] == b'-' {
                                    ranges.push((set[j], set[j + 2]));
                                    j += 3;
                                } else {
                                    ranges.push((set[j], set[j]));
                                    j += 1;
                                }
                            }
                            tokens.push(Token::Set(ranges));
                            i = close;
                        }
                    }
                }
                b'\\' => {
                    if i + 1 < pattern.len() {
                        i += 1;
                        tokens.push(Token::Literal(pattern[i]));
                    }
                }
                _ => tokens.push(Token::Literal(c)),
            }
            i += 1;
        }
        Glob { tokens }
    }

    fn matches_one(token: &Token, b: u8) -> bool {
        match token {
            Token::Any => false,
            Token::One => true,
            Token::Literal(c) => *c == b,
            Token::Set(ranges) => ranges.iter().any(|(lo, hi)| *lo <= b && b <= *hi),
        }
    }

    /// The classic greedy match with backtracking to the most recent `*`.
    fn matches(&self, text: &[u8]) -> bool {
        let tokens = &self.tokens;
        let mut p = 0;
        let mut t = 0;
        let mut star: Option<(usize, usize)> = None;
        while t < text.len() {
            if p < tokens.len() {
                if let Token::Any = tokens[p] {
                    star = Some((p, t));
                    p += 1;
                    continue;
                }
                if Glob::matches_one(&tokens[p], text[t]) {
                    p += 1;
                    t += 1;
                    continue;
                }
            }
            match star {
                Some((star_p, star_t)) => {
                    p = star_p + 1;
                    t = star_t + 1;
                    star = Some((star_p, star_t + 1));
                }
                None => return false,
            }
        }
        while p < tokens.len() {
            if let Token::Any = tokens[p] {
                p += 1;
            } else {
                break;
            }
        }
        p == tokens.len()
    }
}
