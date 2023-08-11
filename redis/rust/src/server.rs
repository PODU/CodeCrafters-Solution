//! Shared server state, the global lock, and the per-connection loop.
//!
//! Like real Redis, only one command runs at a time: every command holds the
//! single lock on `State`. Blocking commands wait on the condition variable,
//! which releases the lock, and every command wakes all waiters when it's done
//! so they can check again.

use std::collections::{HashMap, VecDeque};
use std::net::TcpStream;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex, MutexGuard};
use std::time::Instant;

use crate::aof::Aof;
use crate::client::{Conn, Session};
use crate::commands;
use crate::commands::acl::Acl;
use crate::config::Config;
use crate::db::Database;
use crate::reader::RespReader;

/// Locks a mutex, carrying on even if another thread panicked while holding it.
pub fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(|e| e.into_inner())
}

/// A replica connected to us, and how far into our stream it says it has got.
pub struct Replica {
    pub conn: Arc<Conn>,
    pub acknowledged: i64,
}

/// Everything guarded by the global lock.
pub struct State {
    pub db: Database,
    pub acl: Acl,
    /// Channel name to its subscribers, in the order they subscribed.
    pub subscribers: HashMap<Vec<u8>, Vec<Arc<Conn>>>,
    pub replicas: Vec<Replica>,
    /// How many bytes we've streamed to replicas since starting up.
    pub repl_offset: i64,
    /// Clients blocked in BLPOP, per key, in the order they started waiting.
    pub list_waiters: HashMap<Vec<u8>, VecDeque<u64>>,
    pub next_ticket: u64,
    pub aof: Option<Aof>,
    /// While replaying the AOF, writes must not be appended to it all over again.
    pub replaying: bool,
}

pub struct Server {
    pub state: Mutex<State>,
    pub changed: Condvar,
    pub config: Config,
    pub is_replica: bool,
    next_conn_id: AtomicU64,
}

impl Server {
    pub fn new(config: Config) -> Server {
        let is_replica = config.replica_of().is_some();
        Server {
            state: Mutex::new(State {
                db: Database::new(),
                acl: Acl::new(),
                subscribers: HashMap::new(),
                replicas: Vec::new(),
                repl_offset: 0,
                list_waiters: HashMap::new(),
                next_ticket: 0,
                aof: None,
                replaying: false,
            }),
            changed: Condvar::new(),
            config,
            is_replica,
            next_conn_id: AtomicU64::new(1),
        }
    }

    pub fn new_conn(&self, writer: Option<TcpStream>) -> Arc<Conn> {
        let id = self.next_conn_id.fetch_add(1, Ordering::Relaxed);
        Arc::new(Conn::new(id, writer))
    }

    /// Takes the global lock for running commands.
    pub fn ctx(&self) -> Ctx<'_> {
        Ctx {
            guard: Some(lock(&self.state)),
            changed: &self.changed,
            config: &self.config,
            is_replica: self.is_replica,
        }
    }

    /// Wakes every blocked command so it can check whether it can go now.
    pub fn notify(&self) {
        self.changed.notify_all();
    }
}

/// What a command handler gets: the locked state, plus a way to wait for changes.
pub struct Ctx<'a> {
    guard: Option<MutexGuard<'a, State>>,
    changed: &'a Condvar,
    pub config: &'a Config,
    pub is_replica: bool,
}

impl<'a> Ctx<'a> {
    pub fn st(&mut self) -> &mut State {
        &mut **self.guard.as_mut().expect("the state lock is held")
    }

    /// Releases the lock until something changes or the deadline passes (`None` waits forever).
    pub fn wait(&mut self, deadline: Option<Instant>) {
        let guard = self.guard.take().expect("the state lock is held");
        let guard = match deadline {
            None => self.changed.wait(guard).unwrap_or_else(|e| e.into_inner()),
            Some(d) => {
                let timeout = d.saturating_duration_since(Instant::now());
                self.changed.wait_timeout(guard, timeout).unwrap_or_else(|e| e.into_inner()).0
            }
        };
        self.guard = Some(guard);
    }
}

/// True once a deadline has passed. `None` never does.
pub fn expired(deadline: Option<Instant>) -> bool {
    match deadline {
        Some(d) => Instant::now() >= d,
        None => false,
    }
}

pub fn serve(server: Arc<Server>, stream: TcpStream) {
    let _ = stream.set_nodelay(true);
    let writer = match stream.try_clone() {
        Ok(w) => w,
        Err(_) => return,
    };
    let conn = server.new_conn(Some(writer));
    let authenticated = lock(&server.state).acl.passwordless_login();
    let mut session = Session::new(conn.clone(), authenticated);
    let mut reader = RespReader::new(stream);

    // Any read error, including a client vanishing mid-command, just ends the connection.
    while let Ok(Some(command)) = reader.read_command() {
        if command.is_empty() {
            continue;
        }
        if let Some(reply) = commands::handle(&server, &mut session, command) {
            conn.send(&reply);
        }
    }
    commands::disconnected(&server, &session);
}
