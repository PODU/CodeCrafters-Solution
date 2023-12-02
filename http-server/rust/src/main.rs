mod request;
mod response;
mod routes;
mod server;

use std::env;
use std::path::PathBuf;
use std::process;

use routes::Routes;

const DEFAULT_PORT: u16 = 4221;

/// ./your_program.sh [--directory <dir>]
fn main() {
    let mut directory = None;
    let mut args = env::args_os().skip(1);
    while let Some(arg) = args.next() {
        let value = if arg == "--directory" { args.next() } else { None };
        match value {
            Some(dir) => directory = Some(PathBuf::from(dir)),
            None => {
                eprintln!("usage: ./your_program.sh [--directory <dir>]");
                process::exit(1);
            }
        }
    }

    // PORT lets several servers run side by side when testing locally.
    // CodeCrafters never sets it, so the tester always gets 4221.
    let port = env::var("PORT")
        .ok()
        .and_then(|port| port.parse().ok())
        .unwrap_or(DEFAULT_PORT);

    if let Err(e) = Routes::new(directory).and_then(|routes| server::serve(port, routes)) {
        eprintln!("Server stopped: {e}");
        process::exit(1);
    }
}
