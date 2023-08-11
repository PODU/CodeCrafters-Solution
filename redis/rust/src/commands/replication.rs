//! The master's side of replication: handshakes, forwarding writes, and WAIT.

use std::time::{Duration, Instant};

use crate::client::Session;
use crate::error::{arg, int_arg, parse_i32, parse_int, CmdResult};
use crate::resp;
use crate::server::{expired, Ctx, Replica, State};

pub const REPLICATION_ID: &str = "8371b4fb1155b71f4a04d3e1bc3e18c4a990aeeb";

/// A snapshot of an empty database, sent to every new replica. Taken from real Redis 7.2.
const EMPTY_SNAPSHOT: [u8; 88] = [
    0x52, 0x45, 0x44, 0x49, 0x53, 0x30, 0x30, 0x31, 0x31, 0xfa, 0x09, 0x72, 0x65, 0x64, 0x69, 0x73,
    0x2d, 0x76, 0x65, 0x72, 0x05, 0x37, 0x2e, 0x32, 0x2e, 0x30, 0xfa, 0x0a, 0x72, 0x65, 0x64, 0x69,
    0x73, 0x2d, 0x62, 0x69, 0x74, 0x73, 0xc0, 0x40, 0xfa, 0x05, 0x63, 0x74, 0x69, 0x6d, 0x65, 0xc2,
    0x6d, 0x08, 0xbc, 0x65, 0xfa, 0x08, 0x75, 0x73, 0x65, 0x64, 0x2d, 0x6d, 0x65, 0x6d, 0xc2, 0xb0,
    0xc4, 0x10, 0x00, 0xfa, 0x08, 0x61, 0x6f, 0x66, 0x2d, 0x62, 0x61, 0x73, 0x65, 0xc0, 0x00, 0xff,
    0xf0, 0x6e, 0x3b, 0xfe, 0xc0, 0xff, 0x5a, 0xa2,
];

fn get_ack() -> Vec<u8> {
    resp::bulk_array(&["REPLCONF", "GETACK", "*"])
}

pub fn info(st: &State, is_replica: bool) -> String {
    format!(
        "# Replication\r\nrole:{}\r\nconnected_slaves:{}\r\nmaster_replid:{}\r\nmaster_repl_offset:{}\r\n",
        if is_replica { "slave" } else { "master" },
        st.replicas.len(),
        REPLICATION_ID,
        st.repl_offset
    )
}

pub fn replconf(st: &mut State, session: &Session, args: &[Vec<u8>]) -> CmdResult {
    if arg(args, 1)?.eq_ignore_ascii_case(b"ACK") {
        // A replica answering our GETACK. WAIT might be waiting for exactly this.
        let offset = parse_int(arg(args, 2)?)?;
        let id = session.conn.id;
        for replica in st.replicas.iter_mut() {
            if replica.conn.id == id {
                replica.acknowledged = offset;
            }
        }
        return Ok(None);
    }
    Ok(Some(resp::ok())) // listening-port and capa are only informational
}

/// We always do a full resync: say so, then send the whole (empty) snapshot.
pub fn psync(st: &mut State, session: &Session) -> CmdResult {
    st.replicas.push(Replica { conn: session.conn.clone(), acknowledged: 0 });
    let mut reply = resp::simple(&format!("FULLRESYNC {} {}", REPLICATION_ID, st.repl_offset));
    reply.extend_from_slice(format!("${}\r\n", EMPTY_SNAPSHOT.len()).as_bytes());
    reply.extend_from_slice(&EMPTY_SNAPSHOT);
    Ok(Some(reply))
}

pub fn propagate(st: &mut State, command: &[Vec<u8>]) {
    if st.replicas.is_empty() {
        return;
    }
    let encoded = resp::bulk_array(command);
    for replica in &st.replicas {
        replica.conn.send(&encoded);
    }
    st.repl_offset += encoded.len() as i64;
}

/// WAIT numreplicas timeout: how many replicas have everything we've sent so far?
pub fn wait(ctx: &mut Ctx<'_>, args: &[Vec<u8>]) -> CmdResult {
    let wanted = parse_i32(arg(args, 1)?)? as i64;
    let timeout_millis = int_arg(args, 2)?;

    let target = {
        let st = ctx.st();
        // Nothing's been written yet, so every replica is trivially up to date.
        if st.repl_offset == 0 || st.replicas.is_empty() {
            return Ok(Some(resp::integer(st.replicas.len() as i64)));
        }
        let target = st.repl_offset;
        let request = get_ack();
        for replica in &st.replicas {
            replica.conn.send(&request);
        }
        st.repl_offset += request.len() as i64;
        target
    };

    let deadline = if timeout_millis == 0 {
        None
    } else if timeout_millis < 0 {
        Some(Instant::now())
    } else {
        Instant::now().checked_add(Duration::from_millis(timeout_millis as u64))
    };
    while (caught_up(ctx.st(), target) as i64) < wanted {
        if expired(deadline) {
            break;
        }
        ctx.wait(deadline);
    }
    Ok(Some(resp::integer(caught_up(ctx.st(), target) as i64)))
}

fn caught_up(st: &State, target: i64) -> usize {
    st.replicas.iter().filter(|r| r.acknowledged >= target).count()
}

/// Whether a command from our master is `REPLCONF GETACK ...`.
pub fn is_get_ack(command: &[Vec<u8>]) -> bool {
    command.len() >= 2
        && command[0].eq_ignore_ascii_case(b"REPLCONF")
        && command[1].eq_ignore_ascii_case(b"GETACK")
}
