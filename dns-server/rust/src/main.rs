mod forwarder;
mod message;
mod server;

use std::env;
use std::net::{SocketAddr, ToSocketAddrs};
use std::process;

use forwarder::Forwarder;
use server::Server;

const DEFAULT_PORT: u16 = 2053;

/// ./your_program.sh [--resolver <ip>:<port>]
fn main() {
    let mut forwarder = None;
    let mut args = env::args_os().skip(1);
    while let Some(arg) = args.next() {
        let value = if arg == "--resolver" { args.next() } else { None };
        let Some(address) = value else {
            eprintln!("usage: ./your_program.sh [--resolver <ip>:<port>]");
            process::exit(1);
        };
        match parse_address(&address.to_string_lossy()) {
            Ok(upstream) => forwarder = Some(Forwarder::new(upstream)),
            Err(e) => {
                eprintln!("{e}");
                process::exit(1);
            }
        }
    }

    // PORT lets several servers run side by side when testing locally.
    // CodeCrafters never sets it, so the tester always gets 2053.
    let port = env::var("PORT")
        .ok()
        .and_then(|port| port.parse().ok())
        .unwrap_or(DEFAULT_PORT);

    if let Err(e) = Server::new(forwarder).serve(port) {
        eprintln!("Server stopped: {e}");
        process::exit(1);
    }
}

/// "1.2.3.4:53". The port is split off at the last colon.
fn parse_address(address: &str) -> Result<SocketAddr, String> {
    let (host, port) = match address.rsplit_once(':') {
        Some((host, port)) => {
            let port = port.parse::<u16>().map_err(|_| format!("bad port in {address}"))?;
            (host, port)
        }
        None => (address, 53),
    };
    (host, port)
        .to_socket_addrs()
        .ok()
        .and_then(|mut addresses| addresses.next())
        .ok_or_else(|| format!("can't resolve {host}"))
}
