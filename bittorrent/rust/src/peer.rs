//! One TCP connection to one peer, speaking the BitTorrent peer protocol (BEP 3)
//! and the extension protocol (BEP 10).

use std::io::{BufReader, ErrorKind, Read, Write};
use std::net::{SocketAddr, TcpStream};
use std::sync::OnceLock;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use crate::Result;
use crate::bencode::{self, Value};
use crate::sha1::sha1;

const PROTOCOL: &[u8] = b"BitTorrent protocol";
const BLOCK_SIZE: usize = 16 * 1024;
const MAX_PENDING_REQUESTS: usize = 5;
// Real messages are at most a 16 KiB block plus a header; anything far bigger is garbage.
const MAX_MESSAGE_LENGTH: usize = 16 * 1024 * 1024;

// The ID we ask peers to use when they send us ut_metadata messages. Any value from 1 to 255 works.
const OUR_METADATA_EXTENSION_ID: u8 = 16;

const CHOKE: u8 = 0;
const UNCHOKE: u8 = 1;
const INTERESTED: u8 = 2;
const BITFIELD: u8 = 5;
const REQUEST: u8 = 6;
const PIECE: u8 = 7;
const EXTENDED: u8 = 20;

struct Message {
    id: u8,
    payload: Vec<u8>,
}

pub struct PeerConnection {
    reader: BufReader<TcpStream>,
    writer: TcpStream,
    remote_peer_id: [u8; 20],
    remote_supports_extensions: bool,
    remote_metadata_extension_id: Option<i64>,
    saw_bitfield: bool,
    choked: bool,
    sent_interested: bool,
}

impl PeerConnection {
    /// Connects and does the opening handshake. With extensions on, we also say we speak BEP 10.
    pub fn open(peer: SocketAddr, info_hash: &[u8; 20], with_extensions: bool) -> Result<PeerConnection> {
        let stream = TcpStream::connect_timeout(&peer, Duration::from_secs(10))?;
        // a peer that goes quiet this long isn't coming back
        stream.set_read_timeout(Some(Duration::from_secs(30)))?;
        stream.set_write_timeout(Some(Duration::from_secs(30)))?;
        let writer = stream.try_clone()?;
        let mut connection = PeerConnection {
            reader: BufReader::new(stream),
            writer,
            remote_peer_id: [0; 20],
            remote_supports_extensions: false,
            remote_metadata_extension_id: None,
            saw_bitfield: false,
            choked: true,
            sent_interested: false,
        };
        connection.handshake(info_hash, with_extensions)?;
        Ok(connection)
    }

    fn handshake(&mut self, info_hash: &[u8; 20], with_extensions: bool) -> Result<()> {
        let mut reserved = [0u8; 8];
        if with_extensions {
            reserved[5] = 0x10; // bit 20 from the right says "I support the extension protocol"
        }
        let mut message = Vec::with_capacity(68);
        message.push(PROTOCOL.len() as u8);
        message.extend_from_slice(PROTOCOL);
        message.extend_from_slice(&reserved);
        message.extend_from_slice(info_hash);
        message.extend_from_slice(our_peer_id().as_bytes());
        self.writer.write_all(&message)?;

        let mut protocol_length = [0u8; 1];
        self.read_handshake_bytes(&mut protocol_length)?;
        let mut protocol = vec![0u8; protocol_length[0] as usize];
        self.read_handshake_bytes(&mut protocol)?;
        let mut their_reserved = [0u8; 8];
        self.read_handshake_bytes(&mut their_reserved)?;
        let mut their_info_hash = [0u8; 20];
        self.read_handshake_bytes(&mut their_info_hash)?;
        let mut their_peer_id = [0u8; 20];
        self.read_handshake_bytes(&mut their_peer_id)?;
        if protocol != PROTOCOL {
            return Err("peer didn't answer with a BitTorrent handshake".into());
        }
        if their_info_hash != *info_hash {
            return Err("peer is serving a different torrent".into());
        }
        self.remote_peer_id = their_peer_id;
        self.remote_supports_extensions = their_reserved[5] & 0x10 != 0;
        Ok(())
    }

    fn read_handshake_bytes(&mut self, buffer: &mut [u8]) -> Result<()> {
        self.reader.read_exact(buffer).map_err(|error| {
            if error.kind() == ErrorKind::UnexpectedEof {
                "peer didn't answer with a BitTorrent handshake".into()
            } else {
                error.into()
            }
        })
    }

    pub fn remote_peer_id(&self) -> &[u8; 20] {
        &self.remote_peer_id
    }

    /// The peer's ID for ut_metadata, or None if it doesn't support it.
    pub fn remote_metadata_extension_id(&self) -> Option<i64> {
        self.remote_metadata_extension_id
    }

    /// Waits for the peer's bitfield, then trades extension handshakes if the
    /// peer supports them. Afterwards we know which ID it wants for ut_metadata.
    pub fn exchange_extension_handshakes(&mut self) -> Result<()> {
        while !self.saw_bitfield {
            self.next_message()?;
        }
        if !self.remote_supports_extensions {
            return Ok(());
        }
        let handshake = bencode::encode(&Value::dict(vec![(
            "m",
            Value::dict(vec![("ut_metadata", Value::Int(i64::from(OUR_METADATA_EXTENSION_ID)))]),
        )]));
        let mut payload = vec![0u8];
        payload.extend_from_slice(&handshake);
        self.send(EXTENDED, &payload)?;
        while self.remote_metadata_extension_id.is_none() {
            self.next_message()?;
        }
        Ok(())
    }

    /// Asks for the torrent's info dictionary over ut_metadata (BEP 9), and checks it against the info hash.
    pub fn fetch_metadata(&mut self, info_hash: &[u8; 20]) -> Result<Value> {
        let Some(their_id) = self.remote_metadata_extension_id else {
            return Err("peer doesn't support the metadata extension".into());
        };
        let request = bencode::encode(&Value::dict(vec![("msg_type", Value::Int(0)), ("piece", Value::Int(0))]));
        let mut payload = vec![their_id as u8];
        payload.extend_from_slice(&request);
        self.send(EXTENDED, &payload)?;

        loop {
            let message = self.next_message()?;
            if message.id != EXTENDED || message.payload.first() != Some(&OUR_METADATA_EXTENSION_ID) {
                continue;
            }
            // The payload is a bencoded header, and the metadata itself follows straight after it.
            let body = &message.payload[1..];
            let (header, header_end) = bencode::decode_prefix(body)?;
            if header.get("msg_type").and_then(Value::as_int) != Some(1) {
                return Err("peer rejected our metadata request".into());
            }
            let metadata = &body[header_end..];
            if sha1(metadata) != *info_hash {
                return Err("metadata from peer doesn't match the info hash".into());
            }
            return bencode::decode(metadata);
        }
    }

    /// Downloads one piece in 16 KiB blocks, keeping a few requests in flight, and checks its hash.
    pub fn download_piece(&mut self, index: usize, size: usize, expected_hash: &[u8; 20]) -> Result<Vec<u8>> {
        if !self.sent_interested {
            self.send(INTERESTED, &[])?;
            self.sent_interested = true;
        }
        while self.choked {
            self.next_message()?;
        }

        let mut piece = vec![0u8; size];
        let block_count = size.div_ceil(BLOCK_SIZE);
        let mut requested = 0;
        let mut received = 0;
        while received < block_count {
            // Asking for one block at a time means a round trip per block. A few at once keeps the pipe full.
            while requested < block_count && requested < received + MAX_PENDING_REQUESTS {
                let begin = requested * BLOCK_SIZE;
                let length = BLOCK_SIZE.min(size - begin);
                let mut request = Vec::with_capacity(12);
                request.extend_from_slice(&(index as u32).to_be_bytes());
                request.extend_from_slice(&(begin as u32).to_be_bytes());
                request.extend_from_slice(&(length as u32).to_be_bytes());
                self.send(REQUEST, &request)?;
                requested += 1;
            }

            let message = self.next_message()?;
            if message.id == CHOKE {
                return Err("peer choked us mid-piece".into());
            }
            if message.id != PIECE {
                continue;
            }
            if message.payload.len() < 8 {
                return Err("peer sent a truncated piece message".into());
            }
            let piece_index = be_u32(&message.payload[0..4]) as usize;
            let begin = be_u32(&message.payload[4..8]) as usize;
            if piece_index == index {
                let block = &message.payload[8..];
                let end = begin
                    .checked_add(block.len())
                    .filter(|&end| end <= size)
                    .ok_or("peer sent a block that doesn't fit in the piece")?;
                piece[begin..end].copy_from_slice(block);
                received += 1;
            }
        }

        if sha1(&piece) != *expected_hash {
            return Err(format!("piece {index} failed its hash check").into());
        }
        Ok(piece)
    }

    /// Reads the next message, skipping keep-alives, and keeps track of the
    /// state messages (choke, unchoke, bitfield, extension handshake) along the way.
    fn next_message(&mut self) -> Result<Message> {
        loop {
            let mut length = [0u8; 4];
            self.reader.read_exact(&mut length)?;
            let length = u32::from_be_bytes(length) as usize;
            if length == 0 {
                continue; // keep-alive
            }
            if length > MAX_MESSAGE_LENGTH {
                return Err(format!("peer sent a {length}-byte message, which is far too big").into());
            }
            let mut body = vec![0u8; length];
            self.reader.read_exact(&mut body)?;
            let payload = body.split_off(1);
            let id = body[0];

            match id {
                CHOKE => self.choked = true,
                UNCHOKE => self.choked = false,
                BITFIELD => self.saw_bitfield = true,
                EXTENDED => {
                    if payload.first() == Some(&0) {
                        self.remember_extension_ids(&payload)?;
                    }
                }
                _ => {}
            }
            return Ok(Message { id, payload });
        }
    }

    fn remember_extension_ids(&mut self, payload: &[u8]) -> Result<()> {
        let handshake = bencode::decode(&payload[1..])?;
        if let Some(id) = handshake
            .get("m")
            .and_then(|extensions| extensions.get("ut_metadata"))
            .and_then(Value::as_int)
        {
            self.remote_metadata_extension_id = Some(id);
        }
        Ok(())
    }

    fn send(&mut self, id: u8, payload: &[u8]) -> Result<()> {
        let mut message = Vec::with_capacity(payload.len() + 5);
        message.extend_from_slice(&((payload.len() + 1) as u32).to_be_bytes());
        message.push(id);
        message.extend_from_slice(payload);
        self.writer.write_all(&message)?;
        Ok(())
    }
}

fn be_u32(bytes: &[u8]) -> u32 {
    u32::from_be_bytes([bytes[0], bytes[1], bytes[2], bytes[3]])
}

/// Picked once per run. Letters and digits only, so it can go into the tracker URL as-is.
pub fn our_peer_id() -> &'static str {
    static PEER_ID: OnceLock<String> = OnceLock::new();
    PEER_ID.get_or_init(random_peer_id)
}

fn random_peer_id() -> String {
    const ALPHABET: &[u8] = b"abcdefghijklmnopqrstuvwxyz0123456789";
    let mut state = random_seed();
    let mut id = String::from("-RT0001-"); // a client tag, as the common peer ID convention suggests
    while id.len() < 20 {
        // xorshift64: plenty random for a peer ID
        state ^= state << 13;
        state ^= state >> 7;
        state ^= state << 17;
        id.push(ALPHABET[(state % ALPHABET.len() as u64) as usize] as char);
    }
    id
}

fn random_seed() -> u64 {
    let mut bytes = [0u8; 8];
    let from_os = std::fs::File::open("/dev/urandom").and_then(|mut file| file.read_exact(&mut bytes));
    if from_os.is_ok() {
        return u64::from_ne_bytes(bytes) | 1;
    }
    // No /dev/urandom: std's randomly keyed hasher, mixed with the time, will do.
    use std::hash::{BuildHasher, Hasher};
    let mut hasher = std::collections::hash_map::RandomState::new().build_hasher();
    hasher.write_u128(SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |time| time.as_nanos()));
    hasher.finish() | 1
}
