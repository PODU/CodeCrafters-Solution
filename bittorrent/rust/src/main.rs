//! The CodeCrafters BitTorrent client: one subcommand per stage.

mod bencode;
mod magnet;
mod peer;
mod sha1;
mod torrent;
mod tracker;

use std::collections::VecDeque;
use std::fs::{File, OpenOptions};
use std::io::{Seek, SeekFrom, Write};
use std::net::{SocketAddr, ToSocketAddrs};
use std::path::Path;
use std::sync::Mutex;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::Duration;

use bencode::Value;
use magnet::Magnet;
use peer::PeerConnection;
use sha1::hex;
use torrent::Torrent;

pub type Result<T> = std::result::Result<T, Box<dyn std::error::Error + Send + Sync>>;

// Magnet links don't tell us the file size, but trackers want a "left" value, and any non-zero one does.
const UNKNOWN_LENGTH: u64 = 999;
const MAX_PEERS: usize = 5;

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    if args.len() < 2 {
        eprintln!("Usage: ./your_program.sh <command> [args...]");
        std::process::exit(1);
    }
    if let Err(error) = run(&args) {
        eprintln!("Error: {error}");
        std::process::exit(1);
    }
}

fn run(args: &[String]) -> Result<()> {
    let command = args[0].as_str();
    match command {
        "decode" => {
            let value = bencode::decode(args[1].as_bytes())?;
            println!("{}", to_json(&value));
        }
        "info" => {
            let torrent = Torrent::from_file(Path::new(&args[1]))?;
            println!("{}", torrent.describe());
        }
        "peers" => {
            let torrent = Torrent::from_file(Path::new(&args[1]))?;
            for peer in tracker::peers(&torrent.tracker_url, &torrent.info_hash, torrent.length)? {
                println!("{peer}");
            }
        }
        "handshake" => {
            need_args(args, 3)?;
            let torrent = Torrent::from_file(Path::new(&args[1]))?;
            let address = resolve(&args[2])?;
            let connection = PeerConnection::open(address, &torrent.info_hash, false)?;
            println!("Peer ID: {}", hex(connection.remote_peer_id()));
        }
        "download_piece" | "magnet_download_piece" => {
            need_args(args, 5)?;
            let (output, source) = output_and_source(args)?;
            let index: usize = args[4]
                .parse()
                .map_err(|_| format!("bad piece index \"{}\"", args[4]))?;
            let downloader = Downloader::new(command == "magnet_download_piece", source)?;
            downloader.download_piece(index, output)?;
        }
        "download" | "magnet_download" => {
            need_args(args, 4)?;
            let (output, source) = output_and_source(args)?;
            let downloader = Downloader::new(command == "magnet_download", source)?;
            downloader.download_all(output)?;
        }
        "magnet_parse" => {
            let magnet = Magnet::parse(&args[1])?;
            println!("Tracker URL: {}", magnet.tracker_url.as_deref().unwrap_or("null"));
            println!("Info Hash: {}", hex(&magnet.info_hash));
        }
        "magnet_handshake" => {
            let magnet = Magnet::parse(&args[1])?;
            magnet_handshake(&magnet)?;
        }
        "magnet_info" => {
            let magnet = Magnet::parse(&args[1])?;
            let torrent = magnet_torrent(&magnet)?;
            println!("{}", torrent.describe());
        }
        _ => {
            eprintln!("Unknown command: {command}");
            std::process::exit(1);
        }
    }
    Ok(())
}

fn need_args(args: &[String], count: usize) -> Result<()> {
    if args.len() < count {
        return Err(format!("{} needs {} argument(s)", args[0], count - 1).into());
    }
    Ok(())
}

/// The download commands look like `<command> -o <output> <source> [piece]`.
fn output_and_source(args: &[String]) -> Result<(&str, &str)> {
    if args[1] != "-o" {
        return Err(format!("usage: {} -o <output> <source> ...", args[0]).into());
    }
    Ok((&args[2], &args[3]))
}

fn resolve(peer: &str) -> Result<SocketAddr> {
    peer.to_socket_addrs()?
        .next()
        .ok_or_else(|| format!("couldn't resolve peer {peer}").into())
}

fn magnet_handshake(magnet: &Magnet) -> Result<()> {
    for peer in tracker::peers(magnet.tracker()?, &magnet.info_hash, UNKNOWN_LENGTH)? {
        let attempt = (|| -> Result<()> {
            let mut connection = PeerConnection::open(peer, &magnet.info_hash, true)?;
            connection.exchange_extension_handshakes()?;
            println!("Peer ID: {}", hex(connection.remote_peer_id()));
            if let Some(id) = connection.remote_metadata_extension_id() {
                println!("Peer Metadata Extension ID: {id}");
            }
            Ok(())
        })();
        match attempt {
            Ok(()) => return Ok(()),
            Err(error) => eprintln!("Skipping peer {peer}: {error}"),
        }
    }
    Err("couldn't complete a handshake with any peer".into())
}

/// Turns a magnet link into a full torrent by asking peers for the info dictionary, one at a time.
fn magnet_torrent(magnet: &Magnet) -> Result<Torrent> {
    let tracker_url = magnet.tracker()?;
    for peer in tracker::peers(tracker_url, &magnet.info_hash, UNKNOWN_LENGTH)? {
        let attempt = (|| -> Result<Torrent> {
            let mut connection = PeerConnection::open(peer, &magnet.info_hash, true)?;
            connection.exchange_extension_handshakes()?;
            let info = connection.fetch_metadata(&magnet.info_hash)?;
            Torrent::from_info(tracker_url.to_string(), &info, magnet.info_hash)
        })();
        match attempt {
            Ok(torrent) => return Ok(torrent),
            Err(error) => eprintln!("Skipping peer {peer}: {error}"),
        }
    }
    Err("no peer would give us the torrent's metadata".into())
}

/// Pieces sit in a shared queue and each peer gets its own thread that takes the
/// next one. If a peer fails, its piece goes back in the queue and that peer is dropped.
struct Downloader {
    torrent: Torrent,
    peers: Vec<SocketAddr>,
    with_extensions: bool,
}

impl Downloader {
    fn new(from_magnet: bool, source: &str) -> Result<Downloader> {
        let torrent = if from_magnet {
            magnet_torrent(&Magnet::parse(source)?)?
        } else {
            Torrent::from_file(Path::new(source))?
        };
        let peers = tracker::peers(&torrent.tracker_url, &torrent.info_hash, torrent.length)?;
        Ok(Downloader { torrent, peers, with_extensions: from_magnet })
    }

    fn download_piece(&self, index: usize, output: &str) -> Result<()> {
        let count = self.torrent.piece_hashes.len();
        if index >= count {
            return Err(format!("piece {index} doesn't exist (the torrent has {count})").into());
        }
        self.download(vec![index], output, true)
    }

    fn download_all(&self, output: &str) -> Result<()> {
        self.download((0..self.torrent.piece_hashes.len()).collect(), output, false)
    }

    /// Writes each piece as soon as it arrives: at the start of the file for a
    /// single-piece download, otherwise at its real place in the file.
    fn download(&self, pieces: Vec<usize>, output: &str, at_start: bool) -> Result<()> {
        if self.peers.is_empty() {
            return Err("the tracker didn't give us any peers".into());
        }
        let remaining = AtomicUsize::new(pieces.len());
        let queue = Mutex::new(VecDeque::from(pieces));
        let file = OpenOptions::new()
            .create(true)
            .write(true)
            .truncate(true)
            .open(output)
            .map_err(|e| format!("{output}: {e}"))?;
        let file = Mutex::new(file);

        std::thread::scope(|scope| {
            for &peer in self.peers.iter().take(MAX_PEERS) {
                let (queue, remaining, file) = (&queue, &remaining, &file);
                scope.spawn(move || {
                    if let Err(error) = self.work(peer, queue, remaining, file, at_start) {
                        eprintln!("Giving up on peer {peer}: {error}");
                    }
                });
            }
        });

        file.into_inner().map_err(|_| "a download thread panicked")?.sync_all()?;
        let left = remaining.load(Ordering::SeqCst);
        if left > 0 {
            return Err(format!("every peer failed with {left} piece(s) still missing").into());
        }
        Ok(())
    }

    fn work(
        &self,
        peer: SocketAddr,
        queue: &Mutex<VecDeque<usize>>,
        remaining: &AtomicUsize,
        file: &Mutex<File>,
        at_start: bool,
    ) -> Result<()> {
        let mut connection = PeerConnection::open(peer, &self.torrent.info_hash, self.with_extensions)?;
        while remaining.load(Ordering::SeqCst) > 0 {
            // Poll rather than block, so we notice when other workers have finished everything.
            let Some(index) = queue.lock().map_err(|_| "queue lock poisoned")?.pop_front() else {
                std::thread::sleep(Duration::from_millis(200));
                continue;
            };
            let result = connection
                .download_piece(index, self.torrent.size_of_piece(index), &self.torrent.piece_hashes[index])
                .and_then(|piece| {
                    let offset = if at_start { 0 } else { index as u64 * self.torrent.piece_length };
                    let mut file = file.lock().map_err(|_| "file lock poisoned")?;
                    file.seek(SeekFrom::Start(offset))?;
                    file.write_all(&piece)?;
                    Ok(())
                });
            if let Err(error) = result {
                if let Ok(mut queue) = queue.lock() {
                    queue.push_front(index);
                }
                return Err(error);
            }
            remaining.fetch_sub(1, Ordering::SeqCst);
        }
        Ok(())
    }
}

/// Compact JSON for `decode`, byte strings shown as UTF-8 text and dictionary keys in sorted order.
fn to_json(value: &Value) -> String {
    let mut out = String::new();
    write_json(value, &mut out);
    out
}

fn write_json(value: &Value, out: &mut String) {
    match value {
        Value::Bytes(bytes) => write_json_string(&String::from_utf8_lossy(bytes), out),
        Value::Int(number) => out.push_str(&number.to_string()),
        Value::List(list) => {
            out.push('[');
            for (i, item) in list.iter().enumerate() {
                if i > 0 {
                    out.push(',');
                }
                write_json(item, out);
            }
            out.push(']');
        }
        Value::Dict(map) => {
            // Sort by the keys as printed (lossy UTF-8), not by raw bytes.
            let mut entries: Vec<(String, &Value)> = map
                .iter()
                .map(|(key, item)| (String::from_utf8_lossy(key).into_owned(), item))
                .collect();
            entries.sort_by(|a, b| a.0.cmp(&b.0));
            out.push('{');
            for (i, (key, item)) in entries.iter().enumerate() {
                if i > 0 {
                    out.push(',');
                }
                write_json_string(key, out);
                out.push(':');
                write_json(item, out);
            }
            out.push('}');
        }
    }
}

fn write_json_string(text: &str, out: &mut String) {
    out.push('"');
    for c in text.chars() {
        match c {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            '\u{8}' => out.push_str("\\b"),
            '\u{c}' => out.push_str("\\f"),
            '\u{2028}' | '\u{2029}' => out.push_str(&format!("\\u{:04x}", c as u32)),
            c if (c as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", c as u32)),
            c => out.push(c),
        }
    }
    out.push('"');
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn decode_to_json() {
        let cases = [
            ("5:hello", "\"hello\""),
            ("i52e", "52"),
            ("i-52e", "-52"),
            ("l5:helloi52ee", "[\"hello\",52]"),
            ("d3:foo3:bar5:helloi52ee", "{\"foo\":\"bar\",\"hello\":52}"),
            ("lli4eei5ee", "[[4],5]"),
        ];
        for (input, expected) in cases {
            assert_eq!(to_json(&bencode::decode(input.as_bytes()).unwrap()), expected);
        }
    }
}
