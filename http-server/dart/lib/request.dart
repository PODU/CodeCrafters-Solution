import 'dart:convert';
import 'dart:typed_data';

import 'byte_reader.dart';

/// The request was malformed. [status] is the error to answer with, usually 400.
class BadRequest implements Exception {
  BadRequest(this.status, this.message);

  final int status;
  final String message;

  @override
  String toString() => 'BadRequest($status): $message';
}

/// One parsed HTTP/1.x request. Header names are stored in lower case, since they're case-insensitive.
class Request {
  Request(this.method, this.target, this.version, this.headers, this.body);

  static const _maxLine = 8 * 1024;
  static const _maxHeaders = 100;
  static const maxBody = 16 * 1024 * 1024;

  final String method;
  final String target;
  final String version;
  final Map<String, String> headers;
  final Uint8List body;

  String? header(String name) => headers[name.toLowerCase()];

  /// The path part of the target, without any "?query".
  String get path {
    final question = target.indexOf('?');
    return question < 0 ? target : target.substring(0, question);
  }

  /// Should the connection stay open after this request? HTTP/1.1 keeps it
  /// open unless told "close", and HTTP/1.0 closes it unless told "keep-alive".
  bool get keepAlive {
    final tokens = header('Connection')?.toLowerCase() ?? '';
    if (version == 'HTTP/1.0') {
      return tokens.contains('keep-alive');
    }
    return !tokens.contains('close');
  }

  /// Reads the next request, or returns null if the client closed the connection cleanly between requests.
  static Future<Request?> read(ByteReader input) async {
    var requestLine = await _readLine(input);
    // Some clients send stray blank lines between requests, and RFC 9112 says to skip them.
    while (requestLine != null && requestLine.isEmpty) {
      requestLine = await _readLine(input);
    }
    if (requestLine == null) {
      return null;
    }

    final parts = requestLine.split(' ');
    // Trailing spaces are tolerated, so "GET / HTTP/1.1 " still counts as three parts.
    while (parts.isNotEmpty && parts.last.isEmpty) {
      parts.removeLast();
    }
    if (parts.length != 3 || parts[0].isEmpty || parts[1].isEmpty) {
      throw BadRequest(400, 'bad request line: $requestLine');
    }
    final version = parts[2];
    if (version != 'HTTP/1.1' && version != 'HTTP/1.0') {
      throw BadRequest(505, 'unsupported version $version');
    }

    final headers = <String, String>{};
    while (true) {
      final line = await _readLine(input);
      if (line == null) {
        throw BadRequest(400, 'connection closed in the middle of the headers');
      }
      if (line.isEmpty) {
        break; // a blank line ends the headers
      }
      if (headers.length >= _maxHeaders) {
        throw BadRequest(431, 'too many headers');
      }
      final colon = line.indexOf(':');
      if (colon <= 0) {
        throw BadRequest(400, 'bad header line: $line');
      }
      final name = line.substring(0, colon).trim().toLowerCase();
      final value = line.substring(colon + 1).trim();
      // A repeated header is the same as one header with the values joined by commas.
      headers.update(name, (first) => '$first, $value', ifAbsent: () => value);
    }

    final body = await _readBody(input, headers);
    return Request(parts[0], parts[1], version, headers, body);
  }

  static Future<Uint8List> _readBody(ByteReader input, Map<String, String> headers) async {
    final transferEncoding = headers['transfer-encoding'];
    if (transferEncoding != null) {
      if (transferEncoding.toLowerCase() != 'chunked') {
        throw BadRequest(501, 'unsupported transfer encoding $transferEncoding');
      }
      return _readChunked(input);
    }

    final contentLength = headers['content-length'];
    if (contentLength == null) {
      return Uint8List(0);
    }
    // radix: 10, or int.tryParse would also accept "0x" hex.
    final length = int.tryParse(contentLength, radix: 10);
    if (length == null || length < 0) {
      throw BadRequest(400, 'bad Content-Length: $contentLength');
    }
    if (length > maxBody) {
      throw BadRequest(413, 'body too big');
    }
    final body = await input.read(length);
    if (body.length < length) {
      throw BadRequest(400, 'connection closed before the whole body arrived');
    }
    return body;
  }

  /// Chunked bodies are a series of "<size in hex>\r\n<data>\r\n", ending with a chunk of size 0.
  static Future<Uint8List> _readChunked(ByteReader input) async {
    final body = BytesBuilder(copy: false);
    while (true) {
      final sizeLine = await _readLine(input);
      if (sizeLine == null) {
        throw BadRequest(400, 'connection closed in the middle of a chunked body');
      }
      final semicolon = sizeLine.indexOf(';'); // chunk extensions can follow the size; they're ignored
      final hex = (semicolon < 0 ? sizeLine : sizeLine.substring(0, semicolon)).trim();
      final size = int.tryParse(hex, radix: 16);
      if (size == null) {
        throw BadRequest(400, 'bad chunk size: $sizeLine');
      }
      if (size < 0 || body.length + size > maxBody) {
        throw BadRequest(413, 'body too big');
      }
      if (size == 0) {
        // Optional trailer headers follow the last chunk, up to a blank line.
        String? trailer;
        do {
          trailer = await _readLine(input);
        } while (trailer != null && trailer.isNotEmpty);
        return body.takeBytes();
      }
      final chunk = await input.read(size);
      if (chunk.length < size) {
        throw BadRequest(400, 'connection closed in the middle of a chunk');
      }
      body.add(chunk);
      await _readLine(input); // the CRLF after each chunk's data
    }
  }

  /// Reads one line, without its line ending. Lines should end in CRLF, but a bare
  /// LF is accepted too. Returns null at the end of the stream if nothing was read.
  static Future<String?> _readLine(ByteReader input) async {
    final line = BytesBuilder(copy: false);
    while (true) {
      final piece = await input.readToNewline();
      if (piece == null) {
        if (line.isEmpty) {
          return null;
        }
        throw BadRequest(400, 'connection closed in the middle of a line');
      }
      line.add(piece);
      final ended = piece.last == 0x0A;
      if (line.length - (ended ? 1 : 0) > _maxLine) {
        throw BadRequest(431, 'line too long');
      }
      if (ended) {
        break;
      }
    }
    final bytes = line.takeBytes();
    var length = bytes.length - 1; // drop the '\n'
    if (length > 0 && bytes[length - 1] == 0x0D) {
      length--;
    }
    return latin1.decode(Uint8List.sublistView(bytes, 0, length));
  }
}
