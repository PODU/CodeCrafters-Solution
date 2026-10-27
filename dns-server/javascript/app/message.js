/**
 * A DNS message: a 12-byte header, then the question, answer, authority and
 * additional sections. The wire format is in RFC 1035, section 4.1.
 */

export const TYPE_A = 1;
export const CLASS_IN = 1;

/** The bytes don't make a valid message, or a name can't be written out. */
export class FormatError extends Error {}

/**
 * Only the flags go in the header. The section counts come from the arrays when the message is written.
 *
 *   header:    { id, response, opcode, authoritative, truncated, recursionDesired, recursionAvailable, responseCode }
 *   question:  { name, type, questionClass }
 *   record:    { name, type, recordClass, ttl, data }  (data is raw bytes: for an A record, the four bytes of the address)
 */
export class Message {
  constructor(header, questions, answers = [], authorities = [], additionals = []) {
    this.header = header;
    this.questions = questions;
    this.answers = answers;
    this.authorities = authorities;
    this.additionals = additionals;
  }

  static parse(packet) {
    const reader = new Reader(packet);
    const id = reader.u16();
    const flags = reader.u16();
    const header = {
      id,
      response: (flags & 0x8000) !== 0,
      opcode: (flags >> 11) & 0xf,
      authoritative: (flags & 0x0400) !== 0,
      truncated: (flags & 0x0200) !== 0,
      recursionDesired: (flags & 0x0100) !== 0,
      recursionAvailable: (flags & 0x0080) !== 0,
      responseCode: flags & 0xf,
    };
    const questionCount = reader.u16();
    const answerCount = reader.u16();
    const authorityCount = reader.u16();
    const additionalCount = reader.u16();

    const questions = [];
    for (let i = 0; i < questionCount; i++) {
      questions.push({ name: reader.name(), type: reader.u16(), questionClass: reader.u16() });
    }
    return new Message(
      header,
      questions,
      reader.records(answerCount),
      reader.records(authorityCount),
      reader.records(additionalCount),
    );
  }

  /** Writes the message out without compressing names. The tester doesn't need it, and the answers stay small. */
  toBytes() {
    const out = [];
    const { header } = this;
    u16(out, header.id);
    const flags =
      (header.response ? 0x8000 : 0) |
      ((header.opcode & 0xf) << 11) |
      (header.authoritative ? 0x0400 : 0) |
      (header.truncated ? 0x0200 : 0) |
      (header.recursionDesired ? 0x0100 : 0) |
      (header.recursionAvailable ? 0x0080 : 0) |
      (header.responseCode & 0xf);
    u16(out, flags);
    u16(out, this.questions.length);
    u16(out, this.answers.length);
    u16(out, this.authorities.length);
    u16(out, this.additionals.length);

    for (const question of this.questions) {
      writeName(out, question.name);
      u16(out, question.type);
      u16(out, question.questionClass);
    }
    for (const section of [this.answers, this.authorities, this.additionals]) {
      for (const record of section) {
        writeName(out, record.name);
        u16(out, record.type);
        u16(out, record.recordClass);
        u16(out, record.ttl >>> 16);
        u16(out, record.ttl);
        u16(out, record.data.length);
        out.push(...record.data);
      }
    }
    return Buffer.from(out);
  }
}

class Reader {
  #packet;
  #position = 0;

  constructor(packet) {
    this.#packet = packet;
  }

  u8() {
    if (this.#position >= this.#packet.length) {
      throw new FormatError("message ends early");
    }
    return this.#packet[this.#position++];
  }

  u16() {
    return (this.u8() << 8) | this.u8();
  }

  u32() {
    return this.u16() * 0x10000 + this.u16();
  }

  records(count) {
    const records = [];
    for (let i = 0; i < count; i++) {
      const name = this.name();
      const type = this.u16();
      const recordClass = this.u16();
      const ttl = this.u32();
      const dataLength = this.u16();
      if (this.#position + dataLength > this.#packet.length) {
        throw new FormatError("record data runs past the end of the message");
      }
      // A copy, so the record doesn't hold on to (or change with) the packet buffer.
      const data = Buffer.from(this.#packet.subarray(this.#position, this.#position + dataLength));
      this.#position += dataLength;
      records.push({ name, type, recordClass, ttl, data });
    }
    return records;
  }

  /**
   * A name is a run of labels, each a length byte and that many characters,
   * ending with a zero length. To save space, a name can instead end with a
   * pointer: two bytes starting with binary 11, whose other 14 bits give
   * the offset of the rest of the name earlier in the message.
   */
  name() {
    const packet = this.#packet;
    const length = packet.length;
    let name = "";
    let cursor = this.#position;
    let jumped = false;
    let jumps = 0;
    while (true) {
      if (cursor >= length) {
        throw new FormatError("name runs past the end of the message");
      }
      const labelLength = packet[cursor];
      if ((labelLength & 0xc0) === 0xc0) {
        if (cursor + 1 >= length) {
          throw new FormatError("name runs past the end of the message");
        }
        if (++jumps > 64) {
          throw new FormatError("compression pointers go round in a loop");
        }
        const target = ((labelLength & 0x3f) << 8) | packet[cursor + 1];
        if (!jumped) {
          this.#position = cursor + 2; // reading carries on after the pointer, not after where it points
          jumped = true;
        }
        cursor = target;
        continue;
      }
      if (labelLength === 0) {
        if (!jumped) {
          this.#position = cursor + 1;
        }
        return name;
      }
      if (cursor + 1 + labelLength > length) {
        throw new FormatError("label runs past the end of the message");
      }
      if (name !== "") {
        name += ".";
      }
      // Latin-1 gives one character per byte, so any label survives the round trip.
      name += packet.toString("latin1", cursor + 1, cursor + 1 + labelLength);
      cursor += 1 + labelLength;
    }
  }
}

/** Writes the low 16 bits of value, high byte first. */
function u16(out, value) {
  out.push((value >> 8) & 0xff, value & 0xff);
}

function writeName(out, name) {
  if (name !== "") {
    for (const label of labels(name)) {
      const bytes = Buffer.from(label, "latin1");
      if (bytes.length === 0 || bytes.length > 63) {
        throw new FormatError(`bad label in ${name}`);
      }
      out.push(bytes.length, ...bytes);
    }
  }
  out.push(0); // the root: an empty label ends every name
}

/** Splits a name at its dots, dropping empty labels at the end the way the Java version's String.split does. */
function labels(name) {
  const parts = name.split(".");
  while (parts.length > 0 && parts[parts.length - 1] === "") {
    parts.pop();
  }
  return parts;
}
