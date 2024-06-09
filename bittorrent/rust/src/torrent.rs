//! What we need to know about a single-file torrent, whether it came from a
//! .torrent file or a magnet link.

use std::path::Path;

use crate::Result;
use crate::bencode::{self, Value};
use crate::sha1::{hex, sha1};

pub struct Torrent {
    pub tracker_url: String,
    pub info_hash: [u8; 20],
    pub length: u64,
    pub piece_length: u64,
    pub piece_hashes: Vec<[u8; 20]>,
}

impl Torrent {
    pub fn from_file(path: &Path) -> Result<Torrent> {
        let bytes = std::fs::read(path).map_err(|e| format!("{}: {e}", path.display()))?;
        let metainfo = bencode::decode(&bytes)?;
        let announce = metainfo
            .get("announce")
            .and_then(Value::as_bytes)
            .ok_or("torrent file has no announce URL")?;
        let announce = String::from_utf8_lossy(announce).into_owned();
        let info = metainfo.get("info").ok_or("torrent file has no info dictionary")?;
        // The info hash is the SHA-1 of the info dictionary exactly as bencoded.
        let info_hash = sha1(&bencode::encode(info));
        Torrent::from_info(announce, info, info_hash)
    }

    /// For magnet links, where the info dictionary arrives from a peer instead of a file.
    pub fn from_info(tracker_url: String, info: &Value, info_hash: [u8; 20]) -> Result<Torrent> {
        let pieces = info
            .get("pieces")
            .and_then(Value::as_bytes)
            .ok_or("info dictionary has no pieces")?;
        if pieces.len() % 20 != 0 {
            return Err("pieces isn't a whole number of 20-byte hashes".into());
        }
        let piece_hashes = pieces
            .chunks_exact(20)
            .map(|chunk| {
                let mut hash = [0u8; 20];
                hash.copy_from_slice(chunk);
                hash
            })
            .collect();
        let length = info
            .get("length")
            .and_then(Value::as_int)
            .filter(|&n| n >= 0)
            .ok_or("info dictionary has no length (multi-file torrents aren't supported)")?;
        let piece_length = info
            .get("piece length")
            .and_then(Value::as_int)
            .filter(|&n| n > 0)
            .ok_or("info dictionary has no piece length")?;
        Ok(Torrent {
            tracker_url,
            info_hash,
            length: length as u64,
            piece_length: piece_length as u64,
            piece_hashes,
        })
    }

    /// Every piece is piece_length long except the last, which gets whatever is left over.
    pub fn size_of_piece(&self, index: usize) -> usize {
        let start = index as u64 * self.piece_length;
        self.piece_length.min(self.length.saturating_sub(start)) as usize
    }

    pub fn describe(&self) -> String {
        let mut text = format!(
            "Tracker URL: {}\nLength: {}\nInfo Hash: {}\nPiece Length: {}\nPiece Hashes:",
            self.tracker_url,
            self.length,
            hex(&self.info_hash),
            self.piece_length
        );
        for hash in &self.piece_hashes {
            text.push('\n');
            text.push_str(&hex(hash));
        }
        text
    }
}
