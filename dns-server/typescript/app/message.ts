// Wire format: RFC 1035 section 4.1.

export const TYPE_A = 1;
export const CLASS_IN = 1;

// Section counts aren't stored; they come from the list lengths on write.
export interface Header {
  id: number;
  response: boolean;
  opcode: number;
  authoritative: boolean;
  truncated: boolean;
  recursionDesired: boolean;
  recursionAvailable: boolean;
  responseCode: number;
}

export interface Question {
  name: string;
  type: number;
  questionClass: number;
}

// data is raw RDATA (for A records, the 4 address bytes).
export interface ResourceRecord {
  name: string;
  type: number;
  recordClass: number;
  ttl: number;
  data: Buffer;
}

export interface Message {
  header: Header;
  questions: Question[];
  answers: ResourceRecord[];
  authorities: ResourceRecord[];
  additionals: ResourceRecord[];
}

export class MalformedMessage extends Error {}

export function parseMessage(packet: Buffer): Message {
  const reader = new Reader(packet);
  const id = reader.u16();
  const flags = reader.u16();
  const header: Header = {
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

  const questions: Question[] = [];
  for (let i = 0; i < questionCount; i++) {
    const name = reader.name();
    const type = reader.u16();
    questions.push({ name, type, questionClass: reader.u16() });
  }
  const answers = reader.records(answerCount);
  const authorities = reader.records(authorityCount);
  return { header, questions, answers, authorities, additionals: reader.records(additionalCount) };
}

class Reader {
  private position = 0;

  constructor(private readonly packet: Buffer) {}

  u8(): number {
    if (this.position >= this.packet.length) {
      throw new MalformedMessage("message ends early");
    }
    return this.packet[this.position++]!;
  }

  u16(): number {
    return (this.u8() << 8) | this.u8();
  }

  u32(): number {
    return this.u16() * 0x10000 + this.u16();
  }

  records(count: number): ResourceRecord[] {
    const records: ResourceRecord[] = [];
    for (let i = 0; i < count; i++) {
      const name = this.name();
      const type = this.u16();
      const recordClass = this.u16();
      const ttl = this.u32();
      const length = this.u16();
      if (this.position + length > this.packet.length) {
        throw new MalformedMessage("record data runs past the end of the message");
      }
      // Copy so the record doesn't pin the whole packet.
      const data = Buffer.from(this.packet.subarray(this.position, this.position + length));
      this.position += length;
      records.push({ name, type, recordClass, ttl, data });
    }
    return records;
  }

  // Length-prefixed labels ending in a zero byte, or in a compression pointer
  // (top two bits 11, low 14 bits = offset of the rest of the name). RFC 1035 4.1.4.
  name(): string {
    const packet = this.packet;
    const labels: string[] = [];
    let cursor = this.position;
    let jumped = false;
    let jumps = 0;
    while (true) {
      if (cursor >= packet.length) {
        throw new MalformedMessage("name runs past the end of the message");
      }
      const len = packet[cursor]!;
      if ((len & 0xc0) === 0xc0) {
        if (cursor + 1 >= packet.length) {
          throw new MalformedMessage("name runs past the end of the message");
        }
        if (++jumps > 64) {
          throw new MalformedMessage("compression pointers go round in a loop");
        }
        const target = ((len & 0x3f) << 8) | packet[cursor + 1]!;
        if (!jumped) {
          this.position = cursor + 2; // resume after the first pointer, not its target
          jumped = true;
        }
        cursor = target;
        continue;
      }
      if (len === 0) {
        if (!jumped) {
          this.position = cursor + 1;
        }
        return labels.join(".");
      }
      if (cursor + 1 + len > packet.length) {
        throw new MalformedMessage("label runs past the end of the message");
      }
      labels.push(packet.toString("latin1", cursor + 1, cursor + 1 + len));
      cursor += 1 + len;
    }
  }
}

// No name compression on write; answers are small enough without it.
export function messageToBytes(message: Message): Buffer {
  const out: number[] = [];
  const { header } = message;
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
  u16(out, message.questions.length);
  u16(out, message.answers.length);
  u16(out, message.authorities.length);
  u16(out, message.additionals.length);

  for (const question of message.questions) {
    writeName(out, question.name);
    u16(out, question.type);
    u16(out, question.questionClass);
  }
  for (const section of [message.answers, message.authorities, message.additionals]) {
    for (const record of section) {
      writeName(out, record.name);
      u16(out, record.type);
      u16(out, record.recordClass);
      u16(out, Math.floor(record.ttl / 0x10000));
      u16(out, record.ttl);
      u16(out, record.data.length);
      out.push(...record.data);
    }
  }
  return Buffer.from(out);
}

function u16(out: number[], value: number): void {
  out.push((value >> 8) & 0xff, value & 0xff);
}

function writeName(out: number[], name: string): void {
  if (name !== "") {
    for (const label of splitLabels(name)) {
      const bytes = Buffer.from(label, "latin1");
      if (bytes.length === 0 || bytes.length > 63) {
        throw new MalformedMessage(`bad label in ${name}`);
      }
      out.push(bytes.length, ...bytes);
    }
  }
  out.push(0); // root label
}

// Like Java's String.split: trailing empty labels are dropped ("a." -> ["a"]).
function splitLabels(name: string): string[] {
  const labels = name.split(".");
  while (labels.length > 0 && labels[labels.length - 1] === "") {
    labels.pop();
  }
  return labels;
}
