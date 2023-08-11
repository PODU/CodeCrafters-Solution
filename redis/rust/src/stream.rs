//! The stream value type.

use std::fmt;

/// Stream IDs compare by time, then by sequence, which the derived order gives us.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub struct Id {
    pub millis: i64,
    pub sequence: i64,
}

impl Id {
    pub const ZERO: Id = Id { millis: 0, sequence: 0 };
    pub const MAX: Id = Id { millis: i64::MAX, sequence: i64::MAX };

    pub fn new(millis: i64, sequence: i64) -> Id {
        Id { millis, sequence }
    }
}

impl fmt::Display for Id {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}-{}", self.millis, self.sequence)
    }
}

pub struct Entry {
    pub id: Id,
    pub fields: Vec<Vec<u8>>,
}

pub struct Stream {
    pub entries: Vec<Entry>,
    pub last_id: Id,
}

impl Stream {
    pub fn new() -> Stream {
        Stream { entries: Vec::new(), last_id: Id::ZERO }
    }
}
