//! Everything we track about one connection.

use std::collections::HashMap;
use std::io::Write;
use std::net::TcpStream;
use std::sync::{Arc, Mutex};

use crate::server::lock;

/// The shareable half of a connection: other connections write to it too, when
/// they PUBLISH to a channel it's in or when it's a replica receiving our writes.
pub struct Conn {
    pub id: u64,
    /// `None` for internal work like replaying the AOF, where nobody's listening.
    writer: Mutex<Option<TcpStream>>,
}

impl Conn {
    pub fn new(id: u64, writer: Option<TcpStream>) -> Conn {
        Conn { id, writer: Mutex::new(writer) }
    }

    pub fn send(&self, bytes: &[u8]) {
        let mut writer = lock(&self.writer);
        if let Some(stream) = writer.as_mut() {
            // A broken connection is noticed (and cleaned up) by its reading side.
            let _ = stream.write_all(bytes);
            let _ = stream.flush();
        }
    }
}

/// The per-connection state that only the connection's own thread touches.
pub struct Session {
    pub conn: Arc<Conn>,
    pub authenticated: bool,
    pub username: Vec<u8>,
    /// Commands waiting for EXEC. `None` when we're not inside MULTI.
    pub queued: Option<Vec<Vec<Vec<u8>>>>,
    /// Set when something sent during MULTI couldn't be queued, which dooms the EXEC.
    pub transaction_rejected: bool,
    /// Key to the version it had when WATCH was called.
    pub watched: HashMap<Vec<u8>, u64>,
    /// Channels we're subscribed to, in the order we joined them.
    pub channels: Vec<Vec<u8>>,
}

impl Session {
    pub fn new(conn: Arc<Conn>, authenticated: bool) -> Session {
        Session {
            conn,
            authenticated,
            username: b"default".to_vec(),
            queued: None,
            transaction_rejected: false,
            watched: HashMap::new(),
            channels: Vec::new(),
        }
    }

    pub fn in_transaction(&self) -> bool {
        self.queued.is_some()
    }

    pub fn is_subscribed(&self) -> bool {
        !self.channels.is_empty()
    }
}
