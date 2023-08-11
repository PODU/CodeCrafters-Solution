//! Routes each command to its handler, after the checks that apply to all of them:
//! authentication, subscribed mode and transactions. Also logs writes.

pub mod acl;
pub mod bitmap;
pub mod geo;
pub mod lists;
pub mod pubsub;
pub mod replication;
pub mod server_cmds;
pub mod sorted_sets;
pub mod streams;
pub mod strings;

use crate::client::Session;
use crate::error::{upper, CmdError, CmdResult};
use crate::resp;
use crate::server::{Ctx, Server, State};

/// These change data, so they get copied to replicas and the AOF.
const WRITES: &[&str] = &[
    "SET", "DEL", "INCR", "RPUSH", "LPUSH", "LPOP", "XADD", "ZADD", "ZREM", "GEOADD", "SETBIT", "BITOP",
];

const ALLOWED_WHILE_SUBSCRIBED: &[&str] =
    &["SUBSCRIBE", "UNSUBSCRIBE", "PSUBSCRIBE", "PUNSUBSCRIBE", "PING", "QUIT", "RESET"];

/// Every command `execute` knows. Anything else can't even be queued in MULTI.
const KNOWN: &[&str] = &[
    "PING", "ECHO", "CONFIG", "INFO", "COMMAND", "SET", "GET", "DEL", "INCR", "TYPE", "KEYS", "SETBIT",
    "GETBIT", "STRLEN", "BITCOUNT", "BITOP", "RPUSH", "LPUSH", "LRANGE", "LLEN", "LPOP", "BLPOP", "XADD",
    "XRANGE", "XREAD", "ZADD", "ZRANK", "ZRANGE", "ZCARD", "ZSCORE", "ZREM", "GEOADD", "GEOPOS", "GEODIST",
    "GEOSEARCH", "SUBSCRIBE", "UNSUBSCRIBE", "PUBLISH", "ACL", "AUTH", "REPLCONF", "PSYNC", "WAIT",
];

fn unknown_command(name: &[u8]) -> Vec<u8> {
    let mut message = b"ERR unknown command '".to_vec();
    message.extend_from_slice(name);
    message.push(b'\'');
    resp::error(&message)
}

/// Handles one command from a client. `None` means nothing should be sent back.
pub fn handle(server: &Server, session: &mut Session, args: Vec<Vec<u8>>) -> Option<Vec<u8>> {
    let name = upper(&args[0]);

    if !session.authenticated && name != "AUTH" {
        return Some(resp::error_str("NOAUTH Authentication required."));
    }
    if session.is_subscribed() && !ALLOWED_WHILE_SUBSCRIBED.contains(&name.as_str()) {
        let mut message = b"ERR Can't execute '".to_vec();
        message.extend_from_slice(&args[0].to_ascii_lowercase());
        message.extend_from_slice(
            b"': only (P|S)SUBSCRIBE / (P|S)UNSUBSCRIBE / PING / QUIT / RESET are allowed in this context",
        );
        return Some(resp::error(&message));
    }

    match name.as_str() {
        "MULTI" => {
            if session.in_transaction() {
                return Some(resp::error_str("ERR MULTI calls can not be nested"));
            }
            session.queued = Some(Vec::new());
            session.transaction_rejected = false;
            return Some(resp::ok());
        }
        "EXEC" => return Some(exec(server, session)),
        "DISCARD" => {
            if !session.in_transaction() {
                return Some(resp::error_str("ERR DISCARD without MULTI"));
            }
            session.queued = None;
            session.watched.clear();
            return Some(resp::ok());
        }
        "WATCH" => return Some(watch(server, session, &args)),
        "UNWATCH" => {
            session.watched.clear();
            return Some(resp::ok());
        }
        _ => {}
    }

    if session.in_transaction() {
        if !KNOWN.contains(&name.as_str()) {
            // Redis refuses the whole transaction once a command in it can't even be queued.
            session.transaction_rejected = true;
            return Some(unknown_command(&args[0]));
        }
        if let Some(queue) = session.queued.as_mut() {
            queue.push(args);
        }
        return Some(resp::simple("QUEUED"));
    }

    let mut ctx = server.ctx();
    let reply = execute(&mut ctx, session, &args);
    drop(ctx);
    server.notify();
    reply
}

/// Commands from our master: no auth, no transactions, and the caller decides what to reply.
pub fn execute_from_master(server: &Server, master: &mut Session, args: &[Vec<u8>]) {
    let mut ctx = server.ctx();
    let _ = execute(&mut ctx, master, args);
    drop(ctx);
    server.notify();
}

pub fn disconnected(server: &Server, session: &Session) {
    let mut ctx = server.ctx();
    let st = ctx.st();
    pubsub::unsubscribe_all(st, session);
    let id = session.conn.id;
    st.replicas.retain(|r| r.conn.id != id);
    drop(ctx);
    server.notify();
}

fn watch(server: &Server, session: &mut Session, args: &[Vec<u8>]) -> Vec<u8> {
    if session.in_transaction() {
        return resp::error_str("ERR WATCH inside MULTI is not allowed");
    }
    if args.len() < 2 {
        return resp::error_str("ERR wrong number of arguments for 'watch' command");
    }
    let mut ctx = server.ctx();
    let st = ctx.st();
    for key in &args[1..] {
        let version = st.db.version(key);
        session.watched.insert(key.clone(), version);
    }
    resp::ok()
}

fn exec(server: &Server, session: &mut Session) -> Vec<u8> {
    let queued = match session.queued.take() {
        Some(q) => q,
        None => return resp::error_str("ERR EXEC without MULTI"),
    };
    if session.transaction_rejected {
        session.watched.clear();
        return resp::error_str("EXECABORT Transaction discarded because of previous errors.");
    }

    let mut ctx = server.ctx();
    // Any change to a watched key since WATCH, even setting it back to the
    // same value, means the transaction was built on stale data.
    let stale = {
        let st = ctx.st();
        session.watched.iter().any(|(key, version)| st.db.version(key) != *version)
    };
    session.watched.clear();
    if stale {
        return resp::null_array();
    }

    let mut replies = Vec::with_capacity(queued.len());
    for command in &queued {
        let reply = execute(&mut ctx, session, command).unwrap_or_else(resp::null_bulk);
        replies.push(reply);
    }
    drop(ctx);
    server.notify();
    resp::array(replies)
}

/// Runs a single command. The caller holds the lock through `ctx`.
pub fn execute(ctx: &mut Ctx<'_>, session: &mut Session, args: &[Vec<u8>]) -> Option<Vec<u8>> {
    let name = upper(&args[0]);
    let result: CmdResult = match name.as_str() {
        "PING" => server_cmds::ping(session, args),
        "ECHO" => server_cmds::echo(args),
        "CONFIG" => server_cmds::config(ctx.config, args),
        "INFO" => server_cmds::info(ctx),
        // redis-cli asks for command docs when it connects. An empty answer keeps it happy.
        "COMMAND" => Ok(Some(resp::empty_array())),

        "SET" => strings::set(ctx.st(), args),
        "GET" => strings::get(ctx.st(), args),
        "DEL" => strings::del(ctx.st(), args),
        "INCR" => strings::incr(ctx.st(), args),
        "TYPE" => strings::type_of(ctx.st(), args),
        "KEYS" => strings::keys(ctx.st(), args),

        "SETBIT" => bitmap::set_bit(ctx.st(), args),
        "GETBIT" => bitmap::get_bit(ctx.st(), args),
        "STRLEN" => bitmap::strlen(ctx.st(), args),
        "BITCOUNT" => bitmap::bit_count(ctx.st(), args),
        "BITOP" => bitmap::bit_op(ctx.st(), args),

        "RPUSH" => lists::push(ctx.st(), args, false),
        "LPUSH" => lists::push(ctx.st(), args, true),
        "LRANGE" => lists::range(ctx.st(), args),
        "LLEN" => lists::len(ctx.st(), args),
        "LPOP" => lists::pop(ctx.st(), args),
        "BLPOP" => lists::blocking_pop(ctx, args),

        "XADD" => streams::add(ctx.st(), args),
        "XRANGE" => streams::range(ctx.st(), args),
        "XREAD" => streams::read(ctx, args),

        "ZADD" => sorted_sets::add(ctx.st(), args),
        "ZRANK" => sorted_sets::rank(ctx.st(), args),
        "ZRANGE" => sorted_sets::range(ctx.st(), args),
        "ZCARD" => sorted_sets::card(ctx.st(), args),
        "ZSCORE" => sorted_sets::score(ctx.st(), args),
        "ZREM" => sorted_sets::remove(ctx.st(), args),

        "GEOADD" => geo::add(ctx.st(), args),
        "GEOPOS" => geo::position(ctx.st(), args),
        "GEODIST" => geo::distance(ctx.st(), args),
        "GEOSEARCH" => geo::search(ctx.st(), args),

        "SUBSCRIBE" => pubsub::subscribe(ctx.st(), session, args),
        "UNSUBSCRIBE" => pubsub::unsubscribe(ctx.st(), session, args),
        "PUBLISH" => pubsub::publish(ctx.st(), args),

        "ACL" => acl::acl(ctx.st(), session, args),
        "AUTH" => acl::auth(ctx.st(), session, args),

        "REPLCONF" => replication::replconf(ctx.st(), session, args),
        "PSYNC" => replication::psync(ctx.st(), session),
        "WAIT" => replication::wait(ctx, args),

        _ => return Some(unknown_command(&args[0])),
    };

    let reply = match result {
        Ok(reply) => reply,
        Err(CmdError::WrongArgs) => Some(resp::error(
            format!("ERR wrong number of arguments for '{}' command", name.to_ascii_lowercase()).as_bytes(),
        )),
        Err(CmdError::NotInteger) => Some(resp::error_str("ERR value is not an integer or out of range")),
        Err(CmdError::Msg(message)) => Some(resp::error(&message)),
    };

    if let Some(r) = &reply {
        if WRITES.contains(&name.as_str()) && !resp::is_error(r) {
            record_write(ctx.st(), args);
        }
    }
    reply
}

/// Hands a write to the AOF and to any replicas.
pub fn record_write(st: &mut State, command: &[Vec<u8>]) {
    if st.replaying {
        return;
    }
    if let Some(aof) = st.aof.as_mut() {
        aof.append(command);
    }
    replication::propagate(st, command);
}
