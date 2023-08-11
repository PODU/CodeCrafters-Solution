//! The keyspace: values, lazy expiry, and the version counters behind WATCH.

use std::collections::{HashMap, VecDeque};
use std::time::{SystemTime, UNIX_EPOCH};

use crate::error::CmdError;
use crate::sorted_set::SortedSet;
use crate::stream::Stream;

pub enum Value {
    Str(Vec<u8>),
    List(VecDeque<Vec<u8>>),
    ZSet(SortedSet),
    Stream(Stream),
}

/// Milliseconds since the Unix epoch, like Java's System.currentTimeMillis().
pub fn now_millis() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

#[derive(Default)]
pub struct Database {
    values: HashMap<Vec<u8>, Value>,
    expires_at: HashMap<Vec<u8>, i64>,
    // Bumped on every change to a key. WATCH remembers these, and EXEC compares.
    versions: HashMap<Vec<u8>, u64>,
}

impl Database {
    pub fn new() -> Database {
        Database::default()
    }

    fn expire_if_due(&mut self, key: &[u8]) {
        let due = match self.expires_at.get(key) {
            Some(deadline) => *deadline <= now_millis(),
            None => false,
        };
        if due {
            self.values.remove(key);
            self.expires_at.remove(key);
        }
    }

    /// The value, or `None` if the key is missing or has expired.
    pub fn get(&mut self, key: &[u8]) -> Option<&Value> {
        self.expire_if_due(key);
        self.values.get(key)
    }

    pub fn get_mut(&mut self, key: &[u8]) -> Option<&mut Value> {
        self.expire_if_due(key);
        self.values.get_mut(key)
    }

    pub fn exists(&mut self, key: &[u8]) -> bool {
        self.get(key).is_some()
    }

    pub fn get_str(&mut self, key: &[u8]) -> Result<Option<&Vec<u8>>, CmdError> {
        match self.get(key) {
            None => Ok(None),
            Some(Value::Str(s)) => Ok(Some(s)),
            Some(_) => Err(CmdError::wrong_type()),
        }
    }

    pub fn get_list(&mut self, key: &[u8]) -> Result<Option<&mut VecDeque<Vec<u8>>>, CmdError> {
        match self.get_mut(key) {
            None => Ok(None),
            Some(Value::List(l)) => Ok(Some(l)),
            Some(_) => Err(CmdError::wrong_type()),
        }
    }

    pub fn get_zset(&mut self, key: &[u8]) -> Result<Option<&mut SortedSet>, CmdError> {
        match self.get_mut(key) {
            None => Ok(None),
            Some(Value::ZSet(z)) => Ok(Some(z)),
            Some(_) => Err(CmdError::wrong_type()),
        }
    }

    pub fn get_stream(&mut self, key: &[u8]) -> Result<Option<&mut Stream>, CmdError> {
        match self.get_mut(key) {
            None => Ok(None),
            Some(Value::Stream(s)) => Ok(Some(s)),
            Some(_) => Err(CmdError::wrong_type()),
        }
    }

    /// The list at `key`, created empty if it's missing.
    pub fn list_or_create(&mut self, key: &[u8]) -> Result<&mut VecDeque<Vec<u8>>, CmdError> {
        if self.get_list(key)?.is_none() {
            self.values.insert(key.to_vec(), Value::List(VecDeque::new()));
        }
        match self.values.get_mut(key) {
            Some(Value::List(l)) => Ok(l),
            _ => Err(CmdError::wrong_type()),
        }
    }

    pub fn zset_or_create(&mut self, key: &[u8]) -> Result<&mut SortedSet, CmdError> {
        if self.get_zset(key)?.is_none() {
            self.values.insert(key.to_vec(), Value::ZSet(SortedSet::new()));
        }
        match self.values.get_mut(key) {
            Some(Value::ZSet(z)) => Ok(z),
            _ => Err(CmdError::wrong_type()),
        }
    }

    pub fn stream_or_create(&mut self, key: &[u8]) -> Result<&mut Stream, CmdError> {
        if self.get_stream(key)?.is_none() {
            self.values.insert(key.to_vec(), Value::Stream(Stream::new()));
        }
        match self.values.get_mut(key) {
            Some(Value::Stream(s)) => Ok(s),
            _ => Err(CmdError::wrong_type()),
        }
    }

    /// Stores a value and leaves any expiry alone. SET clears it separately.
    pub fn put(&mut self, key: &[u8], value: Value) {
        self.values.insert(key.to_vec(), value);
        self.touch(key);
    }

    pub fn expire_at(&mut self, key: &[u8], deadline: Option<i64>) {
        match deadline {
            Some(d) => {
                self.expires_at.insert(key.to_vec(), d);
            }
            None => {
                self.expires_at.remove(key);
            }
        }
    }

    pub fn remove(&mut self, key: &[u8]) -> bool {
        let existed = self.exists(key);
        self.values.remove(key);
        self.expires_at.remove(key);
        if existed {
            self.touch(key);
        }
        existed
    }

    /// Call after changing a value in place, like pushing onto a list.
    pub fn touch(&mut self, key: &[u8]) {
        *self.versions.entry(key.to_vec()).or_insert(0) += 1;
    }

    pub fn version(&self, key: &[u8]) -> u64 {
        self.versions.get(key).copied().unwrap_or(0)
    }

    /// Every key that hasn't expired.
    pub fn keys(&mut self) -> Vec<Vec<u8>> {
        let all: Vec<Vec<u8>> = self.values.keys().cloned().collect();
        all.into_iter().filter(|k| self.exists(k)).collect()
    }

    pub fn type_of(&mut self, key: &[u8]) -> &'static str {
        match self.get(key) {
            None => "none",
            Some(Value::Str(_)) => "string",
            Some(Value::List(_)) => "list",
            Some(Value::ZSet(_)) => "zset",
            Some(Value::Stream(_)) => "stream",
        }
    }
}
