import 'dart:convert';
import 'dart:io';

/// An HTTP response, built up and then written out in one go.
class Response {
  Response(this.status);

  /// A 200 with [text] as a text/plain body.
  /// text comes from the request, which is read as Latin-1 (one char per byte), so
  /// encoding it the same way sends back exactly the bytes the client sent.
  factory Response.text(String text) => Response(200)..setBody('text/plain', latin1.encode(text));

  static const _reasons = {
    200: 'OK',
    201: 'Created',
    400: 'Bad Request',
    403: 'Forbidden',
    404: 'Not Found',
    405: 'Method Not Allowed',
    413: 'Content Too Large',
    431: 'Request Header Fields Too Large',
    500: 'Internal Server Error',
    501: 'Not Implemented',
    505: 'HTTP Version Not Supported',
  };

  final int status;
  final _headers = <String, String>{};
  List<int> _body = const [];

  void setHeader(String name, String value) => _headers[name] = value;

  void setBody(String contentType, List<int> content) {
    _headers['Content-Type'] = contentType;
    _body = content;
  }

  /// Compresses the body with gzip. Content-Length, added when writing, then gives the compressed size.
  void compress() {
    _body = gzip.encode(_body);
    _headers['Content-Encoding'] = 'gzip';
  }

  bool get hasBody => _body.isNotEmpty;

  /// A response to HEAD gets the same headers as GET would, but no body.
  Future<void> writeTo(IOSink out, {required bool includeBody}) async {
    final head = StringBuffer('HTTP/1.1 $status ${_reasons[status] ?? 'Unknown'}\r\n');
    _headers.forEach((name, value) => head.write('$name: $value\r\n'));
    // Content-Length is always sent, even when it's 0. Without it, a client on a
    // kept-alive connection can't tell where this response ends and the next begins.
    head.write('Content-Length: ${_body.length}\r\n');
    head.write('\r\n');
    out.add(latin1.encode(head.toString()));
    if (includeBody) {
      out.add(_body);
    }
    await out.flush();
  }
}
