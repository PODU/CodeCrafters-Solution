//! A Redis server: one thread per connection, with every command run under a single lock.

mod aof;
mod client;
mod commands;
mod config;
mod db;
mod error;
mod numfmt;
mod rdb;
mod reader;
mod replica;
mod resp;
mod server;
mod sha256;
mod sorted_set;
mod stream;

use std::net::TcpListener;
use std::path::Path;
use std::sync::Arc;
use std::thread;

use crate::aof::Aof;
use crate::client::Session;
use crate::config::Config;
use crate::server::Server;

fn main() {
    let args: Vec<String> = std::env::args_os().skip(1).map(|a| a.to_string_lossy().into_owned()).collect();
    let server = Arc::new(Server::new(Config::from_args(&args)));
    restore_persisted_data(&server);

    let port = server.config.port();
    // std sets SO_REUSEADDR on Unix, so quick restarts don't hit "address already in use".
    let listener = TcpListener::bind(("0.0.0.0", port)).expect("couldn't bind the port");

    if let Some(master) = server.config.replica_of() {
        let parts: Vec<&str> = master.split_whitespace().collect();
        if parts.len() >= 2 {
            let host = parts[0].to_string();
            let master_port: u16 = parts[1].parse().expect("--replicaof needs \"host port\"");
            let srv = Arc::clone(&server);
            thread::spawn(move || replica::run(srv, host, master_port, port));
        }
    }

    for stream in listener.incoming() {
        match stream {
            Ok(stream) => {
                let srv = Arc::clone(&server);
                thread::spawn(move || server::serve(srv, stream));
            }
            Err(e) => println!("accept failed: {}", e),
        }
    }
}

/// Loads the AOF when it's switched on, and the RDB snapshot otherwise.
fn restore_persisted_data(server: &Server) {
    if server.config.append_only() {
        let (aof, replay) = match Aof::open(&server.config) {
            Ok(opened) => opened,
            Err(e) => {
                println!("Couldn't open the append-only file: {}", e);
                return;
            }
        };
        let mut replayer = Session::new(server.new_conn(None), true);
        let mut ctx = server.ctx();
        ctx.st().replaying = true;
        for command in &replay {
            let _ = commands::execute(&mut ctx, &mut replayer, command);
        }
        ctx.st().replaying = false;
        ctx.st().aof = Some(aof);
    } else {
        let path = Path::new(&server.config.value("dir")).join(server.config.value("dbfilename"));
        let mut ctx = server.ctx();
        if let Err(e) = rdb::load_file(&path, &mut ctx.st().db) {
            println!("Couldn't load the RDB file: {}", e);
        }
    }
}
