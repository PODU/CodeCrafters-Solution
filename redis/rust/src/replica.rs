//! The replica's side: connect to the master, do the handshake, then apply whatever it sends.

use std::io::{self, Write};
use std::net::TcpStream;
use std::sync::Arc;

use crate::client::Session;
use crate::commands;
use crate::commands::replication::is_get_ack;
use crate::rdb;
use crate::reader::RespReader;
use crate::resp;
use crate::server::Server;

pub fn run(server: Arc<Server>, host: String, port: u16, our_port: u16) {
    if let Err(e) = follow(&server, &host, port, our_port) {
        println!("Lost the connection to the master: {}", e);
    }
}

fn send(out: &mut TcpStream, command: &[&str]) -> io::Result<()> {
    out.write_all(&resp::bulk_array(command))?;
    out.flush()
}

fn follow(server: &Server, host: &str, port: u16, our_port: u16) -> io::Result<()> {
    let stream = TcpStream::connect((host, port))?;
    let _ = stream.set_nodelay(true);
    let mut out = stream.try_clone()?;
    let mut reader = RespReader::new(stream);

    // Each step waits for the master's answer before moving on.
    send(&mut out, &["PING"])?;
    reader.read_line()?;
    let our_port = our_port.to_string();
    send(&mut out, &["REPLCONF", "listening-port", our_port.as_str()])?;
    reader.read_line()?;
    send(&mut out, &["REPLCONF", "capa", "psync2"])?;
    reader.read_line()?;
    send(&mut out, &["PSYNC", "?", "-1"])?;
    reader.read_line()?; // +FULLRESYNC <id> <offset>
    let snapshot = reader.read_snapshot()?;
    {
        let mut ctx = server.ctx();
        if let Err(e) = rdb::load_bytes(&snapshot, &mut ctx.st().db) {
            println!("Couldn't load the master's snapshot: {}", e);
        }
    }

    // From here on the master streams its writes. We apply them without replying,
    // except to GETACK, which asks how many bytes we've processed so far.
    let conn = server.new_conn(Some(out));
    let mut master = Session::new(conn.clone(), true);
    let mut processed: u64 = 0;
    loop {
        let before = reader.bytes_read();
        let command = match reader.read_command()? {
            Some(c) => c,
            None => return Ok(()),
        };
        if is_get_ack(&command) {
            // The answer leaves out this GETACK itself, which is still being processed.
            let processed_text = processed.to_string();
            conn.send(&resp::bulk_array(&["REPLCONF", "ACK", processed_text.as_str()]));
        } else if !command.is_empty() {
            commands::execute_from_master(server, &mut master, &command);
        }
        processed += reader.bytes_read() - before;
    }
}
