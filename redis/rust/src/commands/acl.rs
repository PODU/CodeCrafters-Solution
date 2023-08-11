//! Users, their passwords, and AUTH.

use std::collections::HashMap;

use crate::client::Session;
use crate::error::{arg, rest, upper, CmdError, CmdResult};
use crate::resp;
use crate::sha256;
use crate::server::State;

#[derive(Default)]
struct User {
    no_password: bool,
    /// Like Redis, we only ever keep the SHA-256 of a password, never the password itself.
    password_hashes: Vec<String>,
}

pub struct Acl {
    users: HashMap<Vec<u8>, User>,
}

impl Acl {
    pub fn new() -> Acl {
        // Out of the box the default user needs no password, so everyone gets in.
        let mut users = HashMap::new();
        users.insert(b"default".to_vec(), User { no_password: true, password_hashes: Vec::new() });
        Acl { users }
    }

    /// Whether a brand new connection starts out logged in.
    pub fn passwordless_login(&self) -> bool {
        self.users.get(b"default".as_slice()).map(|u| u.no_password).unwrap_or(false)
    }
}

pub fn acl(st: &mut State, session: &mut Session, args: &[Vec<u8>]) -> CmdResult {
    let sub = arg(args, 1)?;
    match upper(sub).as_str() {
        "WHOAMI" => Ok(Some(resp::bulk(&session.username))),
        "GETUSER" => Ok(Some(describe(&st.acl, arg(args, 2)?))),
        "SETUSER" => {
            let name = arg(args, 2)?;
            let rules = rest(args, 3)?;
            let user = st.acl.users.entry(name.to_vec()).or_default();
            for rule in rules {
                apply(user, rule)?;
            }
            Ok(Some(resp::ok()))
        }
        _ => Err(CmdError::with_bytes("ERR unknown subcommand '", sub, "'")),
    }
}

fn describe(acl: &Acl, name: &[u8]) -> Vec<u8> {
    let user = match acl.users.get(name) {
        Some(u) => u,
        None => return resp::null_bulk(),
    };
    let flags: Vec<&str> = if user.no_password { vec!["nopass"] } else { Vec::new() };
    resp::array(vec![
        resp::bulk(b"flags"),
        resp::bulk_array(&flags),
        resp::bulk(b"passwords"),
        resp::bulk_array(&user.password_hashes),
    ])
}

fn apply(user: &mut User, rule: &[u8]) -> Result<(), CmdError> {
    if let Some(password) = rule.strip_prefix(b">") {
        user.password_hashes.push(sha256::hex_digest(password));
        user.no_password = false;
    } else if let Some(password) = rule.strip_prefix(b"<") {
        let hash = sha256::hex_digest(password);
        if let Some(position) = user.password_hashes.iter().position(|h| *h == hash) {
            user.password_hashes.remove(position);
        }
    } else if rule.eq_ignore_ascii_case(b"nopass") {
        user.no_password = true;
        user.password_hashes.clear();
    } else if rule.eq_ignore_ascii_case(b"resetpass") {
        user.no_password = false;
        user.password_hashes.clear();
    } else if !rule.eq_ignore_ascii_case(b"on") && !rule.eq_ignore_ascii_case(b"off") {
        return Err(CmdError::with_bytes("ERR Error in ACL SETUSER modifier '", rule, "': Syntax error"));
    }
    Ok(())
}

/// AUTH password, or AUTH username password.
pub fn auth(st: &mut State, session: &mut Session, args: &[Vec<u8>]) -> CmdResult {
    if args.len() < 2 {
        return Err(CmdError::WrongArgs);
    }
    let name: &[u8] = if args.len() > 2 { args[1].as_slice() } else { &b"default"[..] };
    let password = &args[args.len() - 1];

    let accepted = match st.acl.users.get(name) {
        Some(user) => user.no_password || user.password_hashes.contains(&sha256::hex_digest(password)),
        None => false,
    };
    if !accepted {
        return Ok(Some(resp::error_str("WRONGPASS invalid username-password pair or user is disabled.")));
    }
    session.authenticated = true;
    session.username = name.to_vec();
    Ok(Some(resp::ok()))
}
