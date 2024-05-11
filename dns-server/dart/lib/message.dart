import 'dart:convert';
import 'dart:typed_data';

/// A DNS message: a 12-byte header, then the question, answer, authority and
/// additional sections. The wire format is in RFC 1035, section 4.1.
class Message {
  Message(this.header, this.questions,
      {this.answers = const [], this.authorities = const [], this.additionals = const []});

  static const typeA = 1;
  static const classIn = 1;

  /// Datagrams are read into buffers this big. Anything longer is cut short,
  /// and then usually fails to parse. DNS over UDP rarely goes past 512 bytes.
  static const maxSize = 4096;

  final Header header;
  final List<Question> questions;
  final List<ResourceRecord> answers;
  final List<ResourceRecord> authorities;
  final List<ResourceRecord> additionals;

  /// Throws a [FormatException] if [packet] isn't a whole, well-formed message.
  static Message parse(Uint8List packet) {
    final reader = _Reader(packet);
    final id = reader.u16();
    final flags = reader.u16();
    final header = Header(
      id: id,
      response: (flags & 0x8000) != 0,
      opcode: (flags >> 11) & 0xF,
      authoritative: (flags & 0x0400) != 0,
      truncated: (flags & 0x0200) != 0,
      recursionDesired: (flags & 0x0100) != 0,
      recursionAvailable: (flags & 0x0080) != 0,
      responseCode: flags & 0xF,
    );
    final questionCount = reader.u16();
    final answerCount = reader.u16();
    final authorityCount = reader.u16();
    final additionalCount = reader.u16();

    final questions = <Question>[];
    for (var i = 0; i < questionCount; i++) {
      questions.add(Question(reader.name(), reader.u16(), reader.u16()));
    }
    return Message(header, questions,
        answers: reader.records(answerCount),
        authorities: reader.records(authorityCount),
        additionals: reader.records(additionalCount));
  }

  /// Writes the message out without compressing names. The tester doesn't need it, and the answers stay small.
  Uint8List toBytes() {
    final out = BytesBuilder();
    _u16(out, header.id);
    final flags = (header.response ? 0x8000 : 0) |
        (header.opcode & 0xF) << 11 |
        (header.authoritative ? 0x0400 : 0) |
        (header.truncated ? 0x0200 : 0) |
        (header.recursionDesired ? 0x0100 : 0) |
        (header.recursionAvailable ? 0x0080 : 0) |
        (header.responseCode & 0xF);
    _u16(out, flags);
    _u16(out, questions.length);
    _u16(out, answers.length);
    _u16(out, authorities.length);
    _u16(out, additionals.length);

    for (final question in questions) {
      _name(out, question.name);
      _u16(out, question.type);
      _u16(out, question.questionClass);
    }
    for (final record in [...answers, ...authorities, ...additionals]) {
      _name(out, record.name);
      _u16(out, record.type);
      _u16(out, record.recordClass);
      _u16(out, record.ttl >> 16);
      _u16(out, record.ttl);
      _u16(out, record.data.length);
      out.add(record.data);
    }
    return out.takeBytes();
  }

  static void _u16(BytesBuilder out, int value) {
    out
      ..addByte((value >> 8) & 0xFF)
      ..addByte(value & 0xFF);
  }

  static void _name(BytesBuilder out, String name) {
    if (name.isNotEmpty) {
      final labels = name.split('.');
      // As in a fully qualified "example.com.", a trailing dot just stands for the root.
      while (labels.isNotEmpty && labels.last.isEmpty) {
        labels.removeLast();
      }
      for (final label in labels) {
        final bytes = latin1.encode(label);
        if (bytes.isEmpty || bytes.length > 63) {
          throw ArgumentError('bad label in $name');
        }
        out
          ..addByte(bytes.length)
          ..add(bytes);
      }
    }
    out.addByte(0); // the root: an empty label ends every name
  }
}

/// Only the flags. The section counts come from the lists when the message is written.
class Header {
  Header({
    required this.id,
    this.response = false,
    this.opcode = 0,
    this.authoritative = false,
    this.truncated = false,
    this.recursionDesired = false,
    this.recursionAvailable = false,
    this.responseCode = 0,
  });

  final int id;
  final bool response;
  final int opcode;
  final bool authoritative;
  final bool truncated;
  final bool recursionDesired;
  final bool recursionAvailable;
  final int responseCode;
}

class Question {
  Question(this.name, this.type, this.questionClass);

  final String name;
  final int type;
  final int questionClass;
}

/// A resource record. [data] is kept as raw bytes: for an A record, the four bytes of the address.
class ResourceRecord {
  ResourceRecord(this.name, this.type, this.recordClass, this.ttl, this.data);

  final String name;
  final int type;
  final int recordClass;
  final int ttl;
  final Uint8List data;
}

class _Reader {
  _Reader(this._packet);

  final Uint8List _packet;
  int _position = 0;

  int u8() {
    if (_position >= _packet.length) {
      throw const FormatException('message ends early');
    }
    return _packet[_position++];
  }

  int u16() => (u8() << 8) | u8();

  int u32() => (u16() << 16) | u16();

  List<ResourceRecord> records(int count) {
    final records = <ResourceRecord>[];
    for (var i = 0; i < count; i++) {
      final recordName = name();
      final type = u16();
      final recordClass = u16();
      final ttl = u32();
      final dataLength = u16();
      if (_position + dataLength > _packet.length) {
        throw const FormatException('record data runs past the end of the message');
      }
      final data = _packet.sublist(_position, _position + dataLength);
      _position += dataLength;
      records.add(ResourceRecord(recordName, type, recordClass, ttl, data));
    }
    return records;
  }

  /// A name is a run of labels, each a length byte and that many characters,
  /// ending with a zero length. To save space, a name can instead end with a
  /// pointer: two bytes starting with binary 11, whose other 14 bits give
  /// the offset of the rest of the name earlier in the message.
  String name() {
    final name = StringBuffer();
    var cursor = _position;
    var jumped = false;
    var jumps = 0;
    while (true) {
      if (cursor >= _packet.length) {
        throw const FormatException('name runs past the end of the message');
      }
      final labelLength = _packet[cursor];
      if ((labelLength & 0xC0) == 0xC0) {
        if (cursor + 1 >= _packet.length) {
          throw const FormatException('name runs past the end of the message');
        }
        if (++jumps > 64) {
          throw const FormatException('compression pointers go round in a loop');
        }
        final target = ((labelLength & 0x3F) << 8) | _packet[cursor + 1];
        if (!jumped) {
          _position = cursor + 2; // reading carries on after the pointer, not after where it points
          jumped = true;
        }
        cursor = target;
        continue;
      }
      if (labelLength == 0) {
        if (!jumped) {
          _position = cursor + 1;
        }
        return name.toString();
      }
      if (cursor + 1 + labelLength > _packet.length) {
        throw const FormatException('label runs past the end of the message');
      }
      if (name.isNotEmpty) {
        name.write('.');
      }
      // Each byte becomes one character, the way ISO-8859-1 decodes.
      name.write(String.fromCharCodes(_packet, cursor + 1, cursor + 1 + labelLength));
      cursor += 1 + labelLength;
    }
  }
}
