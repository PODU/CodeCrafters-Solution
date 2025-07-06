//! Unpacks a packfile into loose objects. A pack is "PACK", a version, an object
//! count, then the objects. Each one is either a whole object, or a delta: a
//! recipe for building it from another object in the pack.
//! See https://git-scm.com/docs/gitformat-pack

use std::collections::HashMap;
use std::io::Read;
use std::rc::Rc;

use anyhow::{Context, Result, bail};
use flate2::bufread::ZlibDecoder;

use crate::objects::{self, Repository};

const OFS_DELTA: u8 = 6; // the base is given as a distance back in the pack
const REF_DELTA: u8 = 7; // the base is given by its hash

struct Resolved {
    kind: String,
    content: Vec<u8>,
}

enum Base {
    Offset(usize),
    Hash(String),
}

struct PendingDelta {
    offset: usize,
    base: Base,
    delta: Vec<u8>,
}

struct Reader<'a> {
    pack: &'a [u8],
    position: usize,
}

impl Reader<'_> {
    fn byte(&mut self) -> Result<u8> {
        let byte = *self.pack.get(self.position).context("pack ended in the middle of an object")?;
        self.position += 1;
        Ok(byte)
    }

    fn bytes(&mut self, count: usize) -> Result<&[u8]> {
        if self.position + count > self.pack.len() {
            bail!("pack ended in the middle of an object");
        }
        let slice = &self.pack[self.position..self.position + count];
        self.position += count;
        Ok(slice)
    }

    /// The OFS_DELTA distance has its own varint flavour: each continuation adds
    /// one before shifting, so that no two encodings mean the same number.
    fn offset_distance(&mut self) -> Result<usize> {
        let mut byte = self.byte()?;
        let mut distance = (byte & 0x7F) as usize;
        while byte & 0x80 != 0 {
            byte = self.byte()?;
            distance = ((distance + 1) << 7) | (byte & 0x7F) as usize;
        }
        Ok(distance)
    }

    /// Inflates the zlib stream at the current position, and moves past exactly the bytes it used.
    fn inflate(&mut self, expected_size: usize) -> Result<Vec<u8>> {
        let pack: &[u8] = self.pack;
        let mut decoder = ZlibDecoder::new(&pack[self.position..]);
        let mut output = Vec::with_capacity(expected_size);
        decoder.read_to_end(&mut output).context("corrupt object in pack")?;
        if output.len() != expected_size {
            bail!("object in pack is {} bytes, expected {expected_size}", output.len());
        }
        self.position += decoder.total_in() as usize;
        Ok(output)
    }
}

/// Returns the number of objects in the pack.
pub fn unpack_into(pack: &[u8], repository: &Repository) -> Result<u32> {
    if pack.len() < 12 || &pack[..4] != b"PACK" {
        bail!("server didn't send a packfile");
    }
    let count = u32::from_be_bytes([pack[8], pack[9], pack[10], pack[11]]);
    let mut reader = Reader { pack, position: 12 };

    let mut by_offset: HashMap<usize, Rc<Resolved>> = HashMap::new();
    let mut by_hash: HashMap<String, Rc<Resolved>> = HashMap::new();
    let mut pending: Vec<PendingDelta> = Vec::new();

    for _ in 0..count {
        let offset = reader.position;
        let first = reader.byte()?;
        let kind = (first >> 4) & 0x07;
        // The size is a varint whose first 4 bits share a byte with the type.
        let mut size = (first & 0x0F) as usize;
        let mut shift = 4;
        let mut byte = first;
        while byte & 0x80 != 0 {
            byte = reader.byte()?;
            size |= ((byte & 0x7F) as usize) << shift;
            shift += 7;
        }

        match kind {
            OFS_DELTA => {
                let distance = reader.offset_distance()?;
                let base_offset = offset.checked_sub(distance).context("delta base is before the pack start")?;
                let delta = reader.inflate(size)?;
                pending.push(PendingDelta { offset, base: Base::Offset(base_offset), delta });
            }
            REF_DELTA => {
                let base_hash = objects::to_hex(reader.bytes(20)?);
                let delta = reader.inflate(size)?;
                pending.push(PendingDelta { offset, base: Base::Hash(base_hash), delta });
            }
            1..=4 => {
                let name = ["commit", "tree", "blob", "tag"][(kind - 1) as usize];
                let object = Rc::new(Resolved { kind: name.to_string(), content: reader.inflate(size)? });
                let hash = repository.write(&object.kind, &object.content)?;
                by_offset.insert(offset, Rc::clone(&object));
                by_hash.insert(hash, object);
            }
            other => bail!("unknown object type {other} in pack"),
        }
    }

    // A delta's base may itself be a delta, so keep going until nothing more can be resolved.
    while !pending.is_empty() {
        let before = pending.len();
        let mut still_waiting = Vec::new();
        for delta in pending {
            let base = match &delta.base {
                Base::Offset(base_offset) => by_offset.get(base_offset).cloned(),
                Base::Hash(base_hash) => by_hash.get(base_hash).cloned().or_else(|| {
                    repository
                        .read(base_hash)
                        .ok()
                        .map(|object| Rc::new(Resolved { kind: object.kind, content: object.content }))
                }),
            };
            let Some(base) = base else {
                still_waiting.push(delta);
                continue;
            };
            let content = apply_delta(&base.content, &delta.delta)?;
            let object = Rc::new(Resolved { kind: base.kind.clone(), content });
            let hash = repository.write(&object.kind, &object.content)?;
            by_offset.insert(delta.offset, Rc::clone(&object));
            by_hash.insert(hash, object);
        }
        if still_waiting.len() == before {
            bail!("{} delta(s) in the pack have no base object", still_waiting.len());
        }
        pending = still_waiting;
    }
    Ok(count)
}

/// A delta starts with the base's size and the result's size, then a list of
/// instructions: copy a range out of the base, or insert new bytes taken from the delta itself.
pub fn apply_delta(base: &[u8], delta: &[u8]) -> Result<Vec<u8>> {
    let mut i = 0;
    let base_size = read_size(delta, &mut i)?;
    let result_size = read_size(delta, &mut i)?;
    if base_size != base.len() {
        bail!("delta expects a base of {base_size} bytes, got {}", base.len());
    }

    let mut result = Vec::with_capacity(result_size);
    while i < delta.len() {
        let instruction = delta[i];
        i += 1;
        if instruction & 0x80 != 0 {
            // Copy. The low 4 bits say which offset bytes follow, the next 3 which size bytes.
            let mut offset = 0usize;
            let mut size = 0usize;
            for bit in 0..4 {
                if instruction & (1 << bit) != 0 {
                    offset |= (*delta.get(i).context("delta is truncated")? as usize) << (8 * bit);
                    i += 1;
                }
            }
            for bit in 0..3 {
                if instruction & (1 << (4 + bit)) != 0 {
                    size |= (*delta.get(i).context("delta is truncated")? as usize) << (8 * bit);
                    i += 1;
                }
            }
            if size == 0 {
                size = 0x10000; // zero means 64 KiB, the one size that doesn't fit in the bits
            }
            let copied = base.get(offset..offset + size).context("delta copies past the end of its base")?;
            result.extend_from_slice(copied);
        } else if instruction != 0 {
            // Insert the next `instruction` bytes of the delta as they are.
            let count = instruction as usize;
            let inserted = delta.get(i..i + count).context("delta is truncated")?;
            result.extend_from_slice(inserted);
            i += count;
        } else {
            bail!("delta contains a reserved zero instruction");
        }
    }
    if result.len() != result_size {
        bail!("delta produced {} bytes, expected {result_size}", result.len());
    }
    Ok(result)
}

/// A plain little-endian varint, as used for the two sizes at the start of a delta.
fn read_size(data: &[u8], cursor: &mut usize) -> Result<usize> {
    let mut value = 0usize;
    let mut shift = 0;
    loop {
        let byte = *data.get(*cursor).context("delta is truncated")?;
        *cursor += 1;
        value |= ((byte & 0x7F) as usize) << shift;
        shift += 7;
        if byte & 0x80 == 0 {
            return Ok(value);
        }
    }
}
