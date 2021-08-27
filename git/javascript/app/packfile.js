const zlib = require("zlib");
const { GitError } = require("./repository");

/*
 * A packfile is "PACK", a version, an object count, then the objects. Each one
 * is either a whole object, or a delta: a recipe for building it from another
 * object in the pack. See https://git-scm.com/docs/gitformat-pack
 */

const TYPE_NAMES = { 1: "commit", 2: "tree", 3: "blob", 4: "tag" };
const OFS_DELTA = 6; // the base is given as a distance back in the pack
const REF_DELTA = 7; // the base is given by its hash

class PackReader {
  constructor(pack) {
    this.pack = pack;
    this.position = 0;
  }

  byte() {
    if (this.position >= this.pack.length) throw new GitError("pack ended in the middle of an object");
    return this.pack[this.position++];
  }

  /** The type, and a size varint whose first 4 bits share a byte with the type. */
  header() {
    let b = this.byte();
    const type = (b >> 4) & 0x07;
    let size = b & 0x0f;
    let shift = 4;
    while (b & 0x80) {
      b = this.byte();
      size += (b & 0x7f) * 2 ** shift; // not <<, which would overflow 32 bits for big objects
      shift += 7;
    }
    return { type, size };
  }

  /**
   * The OFS_DELTA distance has its own varint flavour: each continuation adds
   * one before shifting, so that no two encodings mean the same number.
   */
  offsetDistance() {
    let b = this.byte();
    let distance = b & 0x7f;
    while (b & 0x80) {
      b = this.byte();
      distance = (distance + 1) * 128 + (b & 0x7f);
    }
    return distance;
  }

  /** Inflates the zlib stream at the current position, and moves past exactly the bytes it used. */
  inflate(expectedSize) {
    let result;
    try {
      // With info, zlib also hands back its engine, which counts the input bytes it consumed.
      // It stops at the end of the stream and ignores the rest of the pack.
      result = zlib.inflateSync(this.pack.subarray(this.position), { info: true });
    } catch (e) {
      throw new GitError(`corrupt object in pack: ${e.message}`);
    }
    if (result.buffer.length !== expectedSize) {
      throw new GitError(`pack object is ${result.buffer.length} bytes, expected ${expectedSize}`);
    }
    this.position += result.engine.bytesWritten;
    return result.buffer;
  }
}

/** Writes every object in the pack to the repository. Returns how many there were. */
function unpackInto(pack, repository) {
  if (pack.length < 12 || pack.subarray(0, 4).toString("ascii") !== "PACK") {
    throw new GitError("server didn't send a packfile");
  }
  const count = pack.readUInt32BE(8);
  const reader = new PackReader(pack);
  reader.position = 12;

  const byOffset = new Map();
  const byHash = new Map();
  const store = (offset, object) => {
    byOffset.set(offset, object);
    byHash.set(repository.write(object.type, object.content), object);
  };
  let pending = [];

  for (let i = 0; i < count; i++) {
    const offset = reader.position;
    const { type, size } = reader.header();
    if (type === OFS_DELTA) {
      const baseOffset = offset - reader.offsetDistance();
      pending.push({ offset, baseOffset, delta: reader.inflate(size) });
    } else if (type === REF_DELTA) {
      const baseHash = pack.subarray(reader.position, reader.position + 20).toString("hex");
      reader.position += 20;
      pending.push({ offset, baseHash, delta: reader.inflate(size) });
    } else if (TYPE_NAMES[type]) {
      store(offset, { type: TYPE_NAMES[type], content: reader.inflate(size) });
    } else {
      throw new GitError(`unknown object type ${type} in pack`);
    }
  }

  // A delta's base may itself be a delta, so keep going until nothing more can be resolved.
  while (pending.length > 0) {
    const waiting = [];
    for (const delta of pending) {
      const base = delta.baseHash !== undefined
        ? byHash.get(delta.baseHash) ?? fromRepository(repository, delta.baseHash)
        : byOffset.get(delta.baseOffset);
      if (!base) {
        waiting.push(delta);
        continue;
      }
      store(delta.offset, { type: base.type, content: applyDelta(base.content, delta.delta) });
    }
    if (waiting.length === pending.length) {
      throw new GitError(`${waiting.length} delta(s) in the pack have no base object`);
    }
    pending = waiting;
  }
  return count;
}

function fromRepository(repository, hash) {
  try {
    return repository.read(hash);
  } catch {
    return undefined;
  }
}

/**
 * A delta starts with the base's size and the result's size, then a list of
 * instructions: copy a range out of the base, or insert new bytes taken from the delta itself.
 */
function applyDelta(base, delta) {
  let i = 0;
  // A plain little-endian varint, as used for the two sizes at the start of a delta.
  const readSize = () => {
    let value = 0;
    let shift = 0;
    let b;
    do {
      b = delta[i++];
      value += (b & 0x7f) * 2 ** shift;
      shift += 7;
    } while (b & 0x80);
    return value;
  };
  const baseSize = readSize();
  const resultSize = readSize();
  if (baseSize !== base.length) {
    throw new GitError(`delta expects a base of ${baseSize} bytes, got ${base.length}`);
  }

  const result = Buffer.alloc(resultSize);
  let written = 0;
  while (i < delta.length) {
    const instruction = delta[i++];
    if (instruction & 0x80) {
      // Copy. The low 4 bits say which offset bytes follow, the next 3 which size bytes.
      let offset = 0;
      let size = 0;
      for (let bit = 0; bit < 4; bit++) {
        if (instruction & (1 << bit)) offset += delta[i++] * 2 ** (8 * bit);
      }
      for (let bit = 0; bit < 3; bit++) {
        if (instruction & (1 << (4 + bit))) size += delta[i++] * 2 ** (8 * bit);
      }
      if (size === 0) size = 0x10000; // zero means 64 KiB, the one size that doesn't fit in the bits
      if (offset + size > base.length || written + size > resultSize) {
        throw new GitError("delta copies outside its bounds");
      }
      written += base.copy(result, written, offset, offset + size);
    } else if (instruction !== 0) {
      // Insert the next `instruction` bytes of the delta as they are.
      if (written + instruction > resultSize || i + instruction > delta.length) {
        throw new GitError("delta inserts outside its bounds");
      }
      written += delta.copy(result, written, i, i + instruction);
      i += instruction;
    } else {
      throw new GitError("delta contains a reserved zero instruction");
    }
  }
  if (written !== resultSize) {
    throw new GitError(`delta produced ${written} bytes, expected ${resultSize}`);
  }
  return result;
}

module.exports = { unpackInto, applyDelta };
