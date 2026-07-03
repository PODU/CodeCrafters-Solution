//! Listens for clients and answers their requests. Each connection gets its own
//! thread, and requests on one connection are answered in order.

use std::io::{ErrorKind, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::path::PathBuf;
use std::sync::Arc;
use std::thread;

use anyhow::{Result, bail};

use crate::cluster_metadata::ClusterMetadata;
use crate::wire::{Reader, Writer};
use crate::{api_versions, describe_topic_partitions, fetch, produce};

pub const API_PRODUCE: i16 = 0;
pub const API_FETCH: i16 = 1;
pub const API_VERSIONS: i16 = 18;
pub const API_DESCRIBE_TOPIC_PARTITIONS: i16 = 75;

/// Every request starts with this header (version 2), then the API's own body.
pub struct Request<'a> {
    pub api_key: i16,
    pub api_version: i16,
    pub correlation_id: i32,
    #[allow(dead_code)]
    pub client_id: Option<String>,
    pub body: Reader<'a>,
}

pub struct Broker {
    port: u16,
    log_directory: PathBuf,
}

impl Broker {
    pub fn new(port: u16, log_directory: PathBuf) -> Self {
        Self { port, log_directory }
    }

    pub fn run(self) -> Result<()> {
        // On Unix, std sets SO_REUSEADDR before binding, so a quick restart doesn't trip over the old socket.
        let listener = TcpListener::bind(("0.0.0.0", self.port))?;
        let broker = Arc::new(self);
        for stream in listener.incoming() {
            match stream {
                Ok(stream) => {
                    let broker = Arc::clone(&broker);
                    thread::spawn(move || broker.serve(stream));
                }
                Err(e) => eprintln!("Failed to accept a connection: {e}"),
            }
        }
        Ok(())
    }

    fn serve(&self, mut stream: TcpStream) {
        if let Err(e) = self.serve_requests(&mut stream) {
            let hung_up = e
                .downcast_ref::<std::io::Error>()
                .is_some_and(|e| e.kind() == ErrorKind::UnexpectedEof);
            // The client hanging up between requests is how connections normally end.
            if !hung_up {
                eprintln!("Dropping a connection: {e:#}");
            }
        }
    }

    fn serve_requests(&self, stream: &mut TcpStream) -> Result<()> {
        loop {
            let mut size = [0u8; 4];
            stream.read_exact(&mut size)?;
            let size = usize::try_from(i32::from_be_bytes(size))?;
            let mut message = vec![0u8; size];
            stream.read_exact(&mut message)?;

            let response = self.respond(parse_header(&message)?)?;
            let mut framed = Vec::with_capacity(4 + response.len());
            framed.extend_from_slice(&(response.len() as i32).to_be_bytes());
            framed.extend_from_slice(&response);
            stream.write_all(&framed)?;
        }
    }

    /// The response without its size prefix: the response header, then the body.
    fn respond(&self, request: Request) -> Result<Vec<u8>> {
        let mut response = Writer::new();
        response.int32(request.correlation_id);
        match request.api_key {
            // ApiVersions always uses the old response header with no tagged fields, so
            // that even a client that doesn't know which versions we speak can read it.
            API_VERSIONS => {
                response.bytes(&api_versions::respond(&request));
            }
            API_DESCRIBE_TOPIC_PARTITIONS => {
                let metadata = ClusterMetadata::load(&self.log_directory)?;
                response.empty_tagged_fields().bytes(&describe_topic_partitions::respond(request, &metadata)?);
            }
            API_FETCH => {
                let metadata = ClusterMetadata::load(&self.log_directory)?;
                response.empty_tagged_fields().bytes(&fetch::respond(request, &metadata, &self.log_directory)?);
            }
            API_PRODUCE => {
                let metadata = ClusterMetadata::load(&self.log_directory)?;
                response.empty_tagged_fields().bytes(&produce::respond(request, &metadata, &self.log_directory)?);
            }
            other => bail!("unsupported API key {other}"),
        }
        Ok(response.into_bytes())
    }
}

fn parse_header(message: &[u8]) -> Result<Request<'_>> {
    let mut reader = Reader::new(message);
    let api_key = reader.int16()?;
    let api_version = reader.int16()?;
    let correlation_id = reader.int32()?;
    let client_id = reader.nullable_string()?;
    reader.skip_tagged_fields()?;
    Ok(Request { api_key, api_version, correlation_id, client_id, body: reader })
}
