//! Listens for DNS queries over UDP and answers each one on its own thread.

use std::io;
use std::net::{SocketAddr, UdpSocket};
use std::sync::Arc;
use std::thread;

use crate::forwarder::Forwarder;
use crate::message::{CLASS_IN, Header, Message, Question, ResourceRecord, TYPE_A};

/// Handed out when there's no upstream server, or it had nothing for us.
const PLACEHOLDER_ADDRESS: [u8; 4] = [8, 8, 8, 8];
const PLACEHOLDER_TTL: u32 = 60;
const NOT_IMPLEMENTED: u8 = 4;
const FORMAT_ERROR: u8 = 1;

pub struct Server {
    forwarder: Option<Forwarder>, // None means answer everything ourselves
}

impl Server {
    pub fn new(forwarder: Option<Forwarder>) -> Self {
        Server { forwarder }
    }

    pub fn serve(self, port: u16) -> io::Result<()> {
        let socket = Arc::new(UdpSocket::bind(("0.0.0.0", port))?);
        println!("Listening on UDP port {port}");
        let server = Arc::new(self);
        loop {
            let mut buffer = [0u8; 4096];
            let (length, client) = socket.recv_from(&mut buffer)?;
            let request = buffer[..length].to_vec();
            let socket = Arc::clone(&socket);
            let server = Arc::clone(&server);
            // Forwarding can take a while, so don't make other clients wait behind it.
            thread::spawn(move || server.respond(&socket, &request, client));
        }
    }

    fn respond(&self, socket: &UdpSocket, request: &[u8], client: SocketAddr) {
        let sent = self.answer(request).and_then(|reply| match reply {
            Some(reply) => socket.send_to(&reply, client).map(drop),
            None => Ok(()),
        });
        if let Err(e) = sent {
            eprintln!("Couldn't answer {client}: {e}");
        }
    }

    /// `None` when the request is too broken to reply to.
    fn answer(&self, request: &[u8]) -> io::Result<Option<Vec<u8>>> {
        let query = match Message::parse(request) {
            Ok(query) => query,
            Err(_) => {
                // We can still say "format error", as long as there's an ID to reply to.
                let &[high, low, ..] = request else {
                    return Ok(None);
                };
                let id = u16::from_be_bytes([high, low]);
                return reply(id, 0, false, FORMAT_ERROR, Vec::new(), Vec::new()).map(Some);
            }
        };

        let header = query.header;
        if header.response {
            return Ok(None); // someone sent us a reply; answering it could start an endless back-and-forth
        }
        if header.opcode != 0 {
            return reply(
                header.id,
                header.opcode,
                header.recursion_desired,
                NOT_IMPLEMENTED,
                query.questions,
                Vec::new(),
            )
            .map(Some);
        }

        // Ask about every question at once, so that several questions take no
        // longer than one. The answers still go out in question order.
        let answers = thread::scope(|scope| {
            let pending: Vec<_> = query
                .questions
                .iter()
                .map(|question| scope.spawn(move || self.answers_for(question, header.recursion_desired)))
                .collect();
            let mut answers = Vec::new();
            for handle in pending {
                match handle.join() {
                    Ok(Ok(records)) => answers.extend(records),
                    _ => return Err(io::Error::other("couldn't resolve a question")),
                }
            }
            Ok(answers)
        })?;
        reply(header.id, 0, header.recursion_desired, 0, query.questions, answers).map(Some)
    }

    fn answers_for(&self, question: &Question, recursion_desired: bool) -> io::Result<Vec<ResourceRecord>> {
        if let Some(forwarder) = &self.forwarder
            && let Some(upstream) = forwarder.resolve(question, recursion_desired)?
            && !upstream.is_empty()
        {
            return Ok(upstream);
        }
        // Nobody to ask, or they didn't know: answer A questions with a fixed address.
        if question.question_type == TYPE_A && question.class == CLASS_IN {
            return Ok(vec![ResourceRecord {
                name: question.name.clone(),
                record_type: TYPE_A,
                class: CLASS_IN,
                ttl: PLACEHOLDER_TTL,
                data: PLACEHOLDER_ADDRESS.to_vec(),
            }]);
        }
        Ok(Vec::new())
    }
}

fn reply(
    id: u16,
    opcode: u8,
    recursion_desired: bool,
    response_code: u8,
    questions: Vec<Question>,
    answers: Vec<ResourceRecord>,
) -> io::Result<Vec<u8>> {
    let header = Header {
        id,
        response: true,
        opcode,
        authoritative: false,
        truncated: false,
        recursion_desired,
        recursion_available: false,
        response_code,
    };
    let message = Message { header, questions, answers, authorities: Vec::new(), additionals: Vec::new() };
    Ok(message.to_bytes()?)
}
