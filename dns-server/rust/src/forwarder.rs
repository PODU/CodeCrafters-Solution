//! Passes questions on to another DNS server. That server only answers
//! messages with a single question in them, so each question goes on its own.

use std::hash::{BuildHasher, Hasher, RandomState};
use std::io;
use std::net::{Ipv4Addr, Ipv6Addr, SocketAddr, UdpSocket};
use std::time::{Duration, Instant};

use crate::message::{Header, Message, Question, ResourceRecord};

/// Clients usually give up after about two seconds, so leave time to answer them anyway.
const TIMEOUT: Duration = Duration::from_millis(1000);

pub struct Forwarder {
    upstream: SocketAddr,
}

impl Forwarder {
    pub fn new(upstream: SocketAddr) -> Self {
        Forwarder { upstream }
    }

    /// The upstream server's answers to one question, or `None` if it never replied.
    pub fn resolve(
        &self,
        question: &Question,
        recursion_desired: bool,
    ) -> io::Result<Option<Vec<ResourceRecord>>> {
        // A fresh ID for each query, so a late reply to some earlier query can't be mistaken for this one.
        let id = random_id();
        let query = Message {
            header: Header {
                id,
                response: false,
                opcode: 0,
                authoritative: false,
                truncated: false,
                recursion_desired,
                recursion_available: false,
                response_code: 0,
            },
            questions: vec![question.clone()],
            answers: Vec::new(),
            authorities: Vec::new(),
            additionals: Vec::new(),
        };
        let bytes = query.to_bytes()?;

        // Each query gets its own socket, so replies can't get mixed up between threads.
        let local: SocketAddr = if self.upstream.is_ipv4() {
            (Ipv4Addr::UNSPECIFIED, 0).into()
        } else {
            (Ipv6Addr::UNSPECIFIED, 0).into()
        };
        let socket = UdpSocket::bind(local)?;
        socket.send_to(&bytes, self.upstream)?;
        let mut buffer = [0u8; 4096];
        let deadline = Instant::now() + TIMEOUT;
        loop {
            let Some(remaining) = deadline
                .checked_duration_since(Instant::now())
                .filter(|remaining| !remaining.is_zero())
            else {
                return Ok(None);
            };
            // Stray packets don't get to stretch the wait past the deadline.
            socket.set_read_timeout(Some(remaining))?;
            let length = match socket.recv_from(&mut buffer) {
                Ok((length, _)) => length,
                // Unix reports a read timeout as WouldBlock, Windows as TimedOut.
                Err(e) if matches!(e.kind(), io::ErrorKind::WouldBlock | io::ErrorKind::TimedOut) => {
                    return Ok(None);
                }
                Err(e) => return Err(e),
            };
            let Ok(reply) = Message::parse(&buffer[..length]) else {
                continue; // garbled, so it can't be our reply
            };
            if reply.header.response && reply.header.id == id {
                return Ok(Some(reply.answers));
            }
        }
    }
}

/// A random 16-bit ID. The standard library has no random number generator,
/// but each `RandomState` hashes with its own keys, which start out random,
/// so the hash of nothing at all is a random number.
fn random_id() -> u16 {
    RandomState::new().build_hasher().finish() as u16
}
