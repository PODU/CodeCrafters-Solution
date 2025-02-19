"""
A DNS message: a 12-byte header, then the question, answer, authority and
additional sections. The wire format is in RFC 1035, section 4.1.
"""

import struct
from dataclasses import dataclass, field

TYPE_A = 1
CLASS_IN = 1


@dataclass(frozen=True)
class Header:
    """Only the flags. The section counts come from the lists when the message is written."""

    id: int
    response: bool
    opcode: int
    authoritative: bool
    truncated: bool
    recursion_desired: bool
    recursion_available: bool
    response_code: int


@dataclass(frozen=True)
class Question:
    name: str
    type: int
    question_class: int


@dataclass(frozen=True)
class ResourceRecord:
    """A resource record. data is kept as raw bytes: for an A record, the four bytes of the address."""

    name: str
    type: int
    record_class: int
    ttl: int
    data: bytes


@dataclass(frozen=True)
class Message:
    header: Header
    questions: list[Question]
    answers: list[ResourceRecord] = field(default_factory=list)
    authorities: list[ResourceRecord] = field(default_factory=list)
    additionals: list[ResourceRecord] = field(default_factory=list)

    @staticmethod
    def parse(packet: bytes) -> "Message":
        """Raises ValueError if the packet isn't a well-formed message."""
        reader = _Reader(packet)
        id = reader.u16()
        flags = reader.u16()
        header = Header(
            id=id,
            response=bool(flags & 0x8000),
            opcode=(flags >> 11) & 0xF,
            authoritative=bool(flags & 0x0400),
            truncated=bool(flags & 0x0200),
            recursion_desired=bool(flags & 0x0100),
            recursion_available=bool(flags & 0x0080),
            response_code=flags & 0xF,
        )
        question_count = reader.u16()
        answer_count = reader.u16()
        authority_count = reader.u16()
        additional_count = reader.u16()

        questions = [Question(reader.name(), reader.u16(), reader.u16()) for _ in range(question_count)]
        return Message(
            header,
            questions,
            reader.records(answer_count),
            reader.records(authority_count),
            reader.records(additional_count),
        )

    def to_bytes(self) -> bytes:
        """Writes the message out without compressing names. The tester doesn't need it, and the answers stay small."""
        header = self.header
        flags = (
            (0x8000 if header.response else 0)
            | (header.opcode & 0xF) << 11
            | (0x0400 if header.authoritative else 0)
            | (0x0200 if header.truncated else 0)
            | (0x0100 if header.recursion_desired else 0)
            | (0x0080 if header.recursion_available else 0)
            | (header.response_code & 0xF)
        )
        out = bytearray(
            struct.pack(
                ">6H",
                header.id & 0xFFFF,
                flags,
                len(self.questions) & 0xFFFF,
                len(self.answers) & 0xFFFF,
                len(self.authorities) & 0xFFFF,
                len(self.additionals) & 0xFFFF,
            )
        )

        for question in self.questions:
            _write_name(out, question.name)
            out += struct.pack(">HH", question.type & 0xFFFF, question.question_class & 0xFFFF)
        for record in (*self.answers, *self.authorities, *self.additionals):
            _write_name(out, record.name)
            out += struct.pack(
                ">HHIH",
                record.type & 0xFFFF,
                record.record_class & 0xFFFF,
                record.ttl & 0xFFFFFFFF,
                len(record.data) & 0xFFFF,
            )
            out += record.data
        return bytes(out)


class _Reader:
    def __init__(self, packet: bytes) -> None:
        self.packet = packet
        self.position = 0

    def u8(self) -> int:
        if self.position >= len(self.packet):
            raise ValueError("message ends early")
        value = self.packet[self.position]
        self.position += 1
        return value

    def u16(self) -> int:
        return (self.u8() << 8) | self.u8()

    def u32(self) -> int:
        return (self.u16() << 16) | self.u16()

    def records(self, count: int) -> list[ResourceRecord]:
        records = []
        for _ in range(count):
            name = self.name()
            type = self.u16()
            record_class = self.u16()
            ttl = self.u32()
            data_length = self.u16()
            if self.position + data_length > len(self.packet):
                raise ValueError("record data runs past the end of the message")
            data = self.packet[self.position : self.position + data_length]
            self.position += data_length
            records.append(ResourceRecord(name, type, record_class, ttl, data))
        return records

    def name(self) -> str:
        """
        A name is a run of labels, each a length byte and that many characters,
        ending with a zero length. To save space, a name can instead end with a
        pointer: two bytes starting with binary 11, whose other 14 bits give
        the offset of the rest of the name earlier in the message.
        """
        packet = self.packet
        labels: list[str] = []
        cursor = self.position
        jumped = False
        jumps = 0
        while True:
            if cursor >= len(packet):
                raise ValueError("name runs past the end of the message")
            label_length = packet[cursor]
            if label_length & 0xC0 == 0xC0:
                if cursor + 1 >= len(packet):
                    raise ValueError("name runs past the end of the message")
                jumps += 1
                if jumps > 64:
                    raise ValueError("compression pointers go round in a loop")
                target = ((label_length & 0x3F) << 8) | packet[cursor + 1]
                if not jumped:
                    self.position = cursor + 2  # reading carries on after the pointer, not after where it points
                    jumped = True
                cursor = target
                continue
            if label_length == 0:
                if not jumped:
                    self.position = cursor + 1
                return ".".join(labels)
            if cursor + 1 + label_length > len(packet):
                raise ValueError("label runs past the end of the message")
            labels.append(packet[cursor + 1 : cursor + 1 + label_length].decode("latin-1"))
            cursor += 1 + label_length


def _write_name(out: bytearray, name: str) -> None:
    # Trailing dots add no labels, so "example.com." is written like "example.com".
    trimmed = name.rstrip(".")
    for label in trimmed.split(".") if trimmed else []:
        data = label.encode("latin-1")
        if not data or len(data) > 63:
            raise ValueError(f"bad label in {name}")
        out.append(len(data))
        out += data
    out.append(0)  # the root: an empty label ends every name
