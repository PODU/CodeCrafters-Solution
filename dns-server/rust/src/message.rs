//! A DNS message: a 12-byte header, then the question, answer, authority and
//! additional sections. The wire format is in RFC 1035, section 4.1.

use std::fmt;
use std::io;

pub const TYPE_A: u16 = 1;
pub const CLASS_IN: u16 = 1;

pub struct Message {
    pub header: Header,
    pub questions: Vec<Question>,
    pub answers: Vec<ResourceRecord>,
    pub authorities: Vec<ResourceRecord>,
    pub additionals: Vec<ResourceRecord>,
}

/// Only the flags. The section counts come from the lists when the message is written.
#[derive(Clone, Copy)]
pub struct Header {
    pub id: u16,
    pub response: bool,
    pub opcode: u8,
    pub authoritative: bool,
    pub truncated: bool,
    pub recursion_desired: bool,
    pub recursion_available: bool,
    pub response_code: u8,
}

/// Names are dotted text, one `char` per byte of the label (Latin-1), so that
/// any byte in a label survives being read and written back.
#[derive(Clone)]
pub struct Question {
    pub name: String,
    pub question_type: u16,
    pub class: u16,
}

/// `data` is kept raw: for an A record, the four bytes of the address.
#[derive(Clone)]
pub struct ResourceRecord {
    pub name: String,
    pub record_type: u16,
    pub class: u16,
    pub ttl: u32,
    pub data: Vec<u8>,
}

/// A message that can't be read, or a name that can't be written.
#[derive(Debug)]
pub struct Error(String);

impl Error {
    fn new(message: impl Into<String>) -> Self {
        Error(message.into())
    }
}

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}

impl std::error::Error for Error {}

impl From<Error> for io::Error {
    fn from(error: Error) -> Self {
        io::Error::new(io::ErrorKind::InvalidData, error)
    }
}

impl Message {
    pub fn parse(packet: &[u8]) -> Result<Message, Error> {
        let mut reader = Reader { packet, position: 0 };
        let id = reader.u16()?;
        let flags = reader.u16()?;
        let header = Header {
            id,
            response: (flags & 0x8000) != 0,
            opcode: ((flags >> 11) & 0xF) as u8,
            authoritative: (flags & 0x0400) != 0,
            truncated: (flags & 0x0200) != 0,
            recursion_desired: (flags & 0x0100) != 0,
            recursion_available: (flags & 0x0080) != 0,
            response_code: (flags & 0xF) as u8,
        };
        let question_count = reader.u16()?;
        let answer_count = reader.u16()?;
        let authority_count = reader.u16()?;
        let additional_count = reader.u16()?;

        let mut questions = Vec::new();
        for _ in 0..question_count {
            let name = reader.name()?;
            let question_type = reader.u16()?;
            let class = reader.u16()?;
            questions.push(Question { name, question_type, class });
        }
        let answers = reader.records(answer_count)?;
        let authorities = reader.records(authority_count)?;
        let additionals = reader.records(additional_count)?;
        Ok(Message { header, questions, answers, authorities, additionals })
    }
}

struct Reader<'a> {
    packet: &'a [u8],
    position: usize,
}

impl Reader<'_> {
    fn u8(&mut self) -> Result<u8, Error> {
        let byte = *self
            .packet
            .get(self.position)
            .ok_or_else(|| Error::new("message ends early"))?;
        self.position += 1;
        Ok(byte)
    }

    fn u16(&mut self) -> Result<u16, Error> {
        Ok(u16::from_be_bytes([self.u8()?, self.u8()?]))
    }

    fn u32(&mut self) -> Result<u32, Error> {
        Ok((u32::from(self.u16()?) << 16) | u32::from(self.u16()?))
    }

    fn records(&mut self, count: u16) -> Result<Vec<ResourceRecord>, Error> {
        let mut records = Vec::new();
        for _ in 0..count {
            let name = self.name()?;
            let record_type = self.u16()?;
            let class = self.u16()?;
            let ttl = self.u32()?;
            let data_length = usize::from(self.u16()?);
            let end = self.position + data_length;
            let data = self
                .packet
                .get(self.position..end)
                .ok_or_else(|| Error::new("record data runs past the end of the message"))?
                .to_vec();
            self.position = end;
            records.push(ResourceRecord { name, record_type, class, ttl, data });
        }
        Ok(records)
    }

    /// A name is a run of labels, each a length byte and that many characters,
    /// ending with a zero length. To save space, a name can instead end with a
    /// pointer: two bytes starting with binary 11, whose other 14 bits give
    /// the offset of the rest of the name earlier in the message.
    fn name(&mut self) -> Result<String, Error> {
        let packet = self.packet;
        let mut name = String::new();
        let mut cursor = self.position;
        let mut jumped = false;
        let mut jumps = 0;
        loop {
            let label_length = usize::from(
                *packet
                    .get(cursor)
                    .ok_or_else(|| Error::new("name runs past the end of the message"))?,
            );
            if (label_length & 0xC0) == 0xC0 {
                let low = *packet
                    .get(cursor + 1)
                    .ok_or_else(|| Error::new("name runs past the end of the message"))?;
                jumps += 1;
                if jumps > 64 {
                    return Err(Error::new("compression pointers go round in a loop"));
                }
                if !jumped {
                    self.position = cursor + 2; // reading carries on after the pointer, not after where it points
                    jumped = true;
                }
                cursor = ((label_length & 0x3F) << 8) | usize::from(low);
                continue;
            }
            if label_length == 0 {
                if !jumped {
                    self.position = cursor + 1;
                }
                return Ok(name);
            }
            let label = packet
                .get(cursor + 1..cursor + 1 + label_length)
                .ok_or_else(|| Error::new("label runs past the end of the message"))?;
            if !name.is_empty() {
                name.push('.');
            }
            name.extend(label.iter().map(|&byte| char::from(byte)));
            cursor += 1 + label_length;
        }
    }
}

impl Message {
    /// Writes the message out without compressing names. The tester doesn't need it, and the answers stay small.
    pub fn to_bytes(&self) -> Result<Vec<u8>, Error> {
        let mut out = Vec::with_capacity(512);
        let header = &self.header;
        put_u16(&mut out, header.id);
        let flags = (if header.response { 0x8000 } else { 0 })
            | (u16::from(header.opcode & 0xF) << 11)
            | (if header.authoritative { 0x0400 } else { 0 })
            | (if header.truncated { 0x0200 } else { 0 })
            | (if header.recursion_desired { 0x0100 } else { 0 })
            | (if header.recursion_available { 0x0080 } else { 0 })
            | u16::from(header.response_code & 0xF);
        put_u16(&mut out, flags);
        // Counts and lengths that don't fit in 16 bits wrap around rather than fail.
        put_u16(&mut out, self.questions.len() as u16);
        put_u16(&mut out, self.answers.len() as u16);
        put_u16(&mut out, self.authorities.len() as u16);
        put_u16(&mut out, self.additionals.len() as u16);

        for question in &self.questions {
            put_name(&mut out, &question.name)?;
            put_u16(&mut out, question.question_type);
            put_u16(&mut out, question.class);
        }
        for record in self.answers.iter().chain(&self.authorities).chain(&self.additionals) {
            put_name(&mut out, &record.name)?;
            put_u16(&mut out, record.record_type);
            put_u16(&mut out, record.class);
            out.extend_from_slice(&record.ttl.to_be_bytes());
            put_u16(&mut out, record.data.len() as u16);
            out.extend_from_slice(&record.data);
        }
        Ok(out)
    }
}

fn put_u16(out: &mut Vec<u8>, value: u16) {
    out.extend_from_slice(&value.to_be_bytes());
}

fn put_name(out: &mut Vec<u8>, name: &str) -> Result<(), Error> {
    // Trailing dots add no labels, so "example.com." is written like "example.com".
    let labels = name.trim_end_matches('.');
    if !labels.is_empty() {
        for label in labels.split('.') {
            // Back from one char per byte to the bytes themselves (see Question).
            let bytes: Vec<u8> = label.chars().map(|c| u8::try_from(c).unwrap_or(b'?')).collect();
            if bytes.is_empty() || bytes.len() > 63 {
                return Err(Error::new(format!("bad label in {name}")));
            }
            out.push(bytes.len() as u8);
            out.extend_from_slice(&bytes);
        }
    }
    out.push(0); // the root: an empty label ends every name
    Ok(())
}
