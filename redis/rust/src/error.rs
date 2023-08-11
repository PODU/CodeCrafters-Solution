//! Errors raised inside a command, plus helpers for pulling arguments out of one.

/// Something went wrong running a command. The dispatcher turns it into an error reply.
#[derive(Debug)]
pub enum CmdError {
    /// An argument was missing: `ERR wrong number of arguments for '<name>' command`.
    WrongArgs,
    /// `ERR value is not an integer or out of range`.
    NotInteger,
    /// Any other error, already worded the way the client should see it.
    Msg(Vec<u8>),
}

impl CmdError {
    pub fn msg(text: &str) -> CmdError {
        CmdError::Msg(text.as_bytes().to_vec())
    }

    /// An error whose text embeds bytes the client sent, like a subcommand name.
    pub fn with_bytes(before: &str, middle: &[u8], after: &str) -> CmdError {
        let mut text = before.as_bytes().to_vec();
        text.extend_from_slice(middle);
        text.extend_from_slice(after.as_bytes());
        CmdError::Msg(text)
    }

    pub fn wrong_type() -> CmdError {
        CmdError::msg("WRONGTYPE Operation against a key holding the wrong kind of value")
    }
}

/// What a handler gives back: the encoded reply, or `None` when nothing should be sent.
pub type CmdResult = Result<Option<Vec<u8>>, CmdError>;

/// Argument `i`, or a wrong-number-of-arguments error when there isn't one.
pub fn arg(args: &[Vec<u8>], i: usize) -> Result<&[u8], CmdError> {
    args.get(i).map(|a| a.as_slice()).ok_or(CmdError::WrongArgs)
}

/// Every argument from `from` on. Like Java's subList, asking past the end is an error.
pub fn rest(args: &[Vec<u8>], from: usize) -> Result<&[Vec<u8>], CmdError> {
    if from > args.len() {
        Err(CmdError::WrongArgs)
    } else {
        Ok(&args[from..])
    }
}

/// Parses like Java's Long.parseLong: an optional sign and decimal digits, nothing else.
pub fn parse_i64(text: &[u8]) -> Option<i64> {
    std::str::from_utf8(text).ok()?.parse::<i64>().ok()
}

pub fn parse_int(text: &[u8]) -> Result<i64, CmdError> {
    parse_i64(text).ok_or(CmdError::NotInteger)
}

/// Like Java's Integer.parseInt: also fails when the value doesn't fit in 32 bits.
pub fn parse_i32(text: &[u8]) -> Result<i32, CmdError> {
    let value = parse_int(text)?;
    i32::try_from(value).map_err(|_| CmdError::NotInteger)
}

pub fn int_arg(args: &[Vec<u8>], i: usize) -> Result<i64, CmdError> {
    parse_int(arg(args, i)?)
}

/// Parses a float roughly like Java's Double.parseDouble (surrounding whitespace allowed).
pub fn parse_f64(text: &[u8]) -> Option<f64> {
    let s = std::str::from_utf8(text).ok()?;
    s.trim().parse::<f64>().ok()
}

/// The command name in upper case, for matching against handler names.
pub fn upper(name: &[u8]) -> String {
    String::from_utf8_lossy(name).to_ascii_uppercase()
}
