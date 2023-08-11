//! Commands about the server itself rather than any data.

use crate::client::Session;
use crate::config::Config;
use crate::error::{arg, rest, CmdError, CmdResult};
use crate::resp;
use crate::server::Ctx;

use super::replication;

pub fn ping(session: &Session, args: &[Vec<u8>]) -> CmdResult {
    if session.is_subscribed() {
        let message: &[u8] = if args.len() > 1 { args[1].as_slice() } else { &b""[..] };
        return Ok(Some(resp::bulk_array(&[b"pong".as_slice(), message])));
    }
    if args.len() > 1 {
        Ok(Some(resp::bulk(&args[1])))
    } else {
        Ok(Some(resp::simple("PONG")))
    }
}

pub fn echo(args: &[Vec<u8>]) -> CmdResult {
    Ok(Some(resp::bulk(arg(args, 1)?)))
}

pub fn config(config: &Config, args: &[Vec<u8>]) -> CmdResult {
    let sub = arg(args, 1)?;
    if !sub.eq_ignore_ascii_case(b"GET") {
        return Err(CmdError::with_bytes("ERR CONFIG subcommand '", sub, "' isn't supported"));
    }
    let mut pairs: Vec<Vec<u8>> = Vec::new();
    for name in rest(args, 2)? {
        if let Some(value) = config.get(&String::from_utf8_lossy(name)) {
            pairs.push(name.clone());
            pairs.push(value.as_bytes().to_vec());
        }
    }
    Ok(Some(resp::bulk_array(&pairs)))
}

pub fn info(ctx: &mut Ctx<'_>) -> CmdResult {
    let is_replica = ctx.is_replica;
    let text = replication::info(ctx.st(), is_replica);
    Ok(Some(resp::bulk(text.as_bytes())))
}
