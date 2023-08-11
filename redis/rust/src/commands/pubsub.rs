//! Pub/sub: SUBSCRIBE, UNSUBSCRIBE and PUBLISH.

use crate::client::Session;
use crate::error::{arg, rest, CmdError, CmdResult};
use crate::resp;
use crate::server::State;

/// One confirmation per channel, all sent back together.
pub fn subscribe(st: &mut State, session: &mut Session, args: &[Vec<u8>]) -> CmdResult {
    let channels = rest(args, 1)?;
    if channels.is_empty() {
        return Err(CmdError::WrongArgs);
    }
    let mut confirmations = Vec::with_capacity(channels.len());
    for channel in channels {
        if !session.channels.contains(channel) {
            session.channels.push(channel.clone());
        }
        let listeners = st.subscribers.entry(channel.clone()).or_default();
        if !listeners.iter().any(|c| c.id == session.conn.id) {
            listeners.push(session.conn.clone());
        }
        confirmations.push(confirmation(b"subscribe", channel, session));
    }
    Ok(Some(resp::concat(confirmations)))
}

pub fn unsubscribe(st: &mut State, session: &mut Session, args: &[Vec<u8>]) -> CmdResult {
    // With no channels named, it means every channel we're in.
    let channels: Vec<Vec<u8>> =
        if args.len() > 1 { args[1..].to_vec() } else { session.channels.clone() };
    if channels.is_empty() {
        return Ok(Some(resp::array(vec![resp::bulk(b"unsubscribe"), resp::null_bulk(), resp::integer(0)])));
    }
    let mut confirmations = Vec::with_capacity(channels.len());
    for channel in &channels {
        leave(st, session, channel);
        confirmations.push(confirmation(b"unsubscribe", channel, session));
    }
    Ok(Some(resp::concat(confirmations)))
}

pub fn publish(st: &mut State, args: &[Vec<u8>]) -> CmdResult {
    let channel = arg(args, 1)?;
    let listeners = st.subscribers.get(channel).cloned().unwrap_or_default();
    let message = resp::bulk_array(&[b"message".as_slice(), channel, arg(args, 2)?]);
    for listener in &listeners {
        listener.send(&message);
    }
    Ok(Some(resp::integer(listeners.len() as i64)))
}

/// Called when a connection closes.
pub fn unsubscribe_all(st: &mut State, session: &Session) {
    let id = session.conn.id;
    for channel in &session.channels {
        remove_listener(st, channel, id);
    }
}

fn leave(st: &mut State, session: &mut Session, channel: &[u8]) {
    session.channels.retain(|c| c.as_slice() != channel);
    remove_listener(st, channel, session.conn.id);
}

fn remove_listener(st: &mut State, channel: &[u8], id: u64) {
    let now_empty = match st.subscribers.get_mut(channel) {
        Some(listeners) => {
            listeners.retain(|c| c.id != id);
            listeners.is_empty()
        }
        None => false,
    };
    if now_empty {
        st.subscribers.remove(channel);
    }
}

fn confirmation(kind: &[u8], channel: &[u8], session: &Session) -> Vec<u8> {
    resp::array(vec![resp::bulk(kind), resp::bulk(channel), resp::integer(session.channels.len() as i64)])
}
