import 'dart:convert';
import 'dart:io';

import 'request.dart';
import 'response.dart';

/// The endpoints:
///   GET  /                  200, empty
///   GET  /echo/{text}       the text back, as text/plain
///   GET  /user-agent        the User-Agent header back
///   GET  /files/{name}      a file from the --directory
///   POST /files/{name}      saves the body as a file in the --directory
/// HEAD works wherever GET does.
class Routes {
  Routes(String? directory) : _root = directory == null ? null : _normalize(Directory(directory).absolute.path);

  /// The --directory as normalized path segments, or null when it wasn't given.
  final List<String>? _root;

  static final _separators = Platform.isWindows ? RegExp(r'[\\/]') : RegExp('/');

  Future<Response> handle(Request request) async {
    final path = request.path;
    final method = request.method == 'HEAD' ? 'GET' : request.method;

    if (path == '/') {
      return method == 'GET' ? Response(200) : _notAllowed('GET, HEAD');
    }
    if (path.startsWith('/echo/')) {
      return method == 'GET' ? Response.text(path.substring('/echo/'.length)) : _notAllowed('GET, HEAD');
    }
    if (path == '/user-agent') {
      return method == 'GET' ? Response.text(request.header('User-Agent') ?? '') : _notAllowed('GET, HEAD');
    }
    if (path.startsWith('/files/') && _root != null) {
      final name = path.substring('/files/'.length);
      return switch (method) {
        'GET' => await _readFile(name),
        'POST' => await _writeFile(name, request.body),
        _ => _notAllowed('GET, HEAD, POST'),
      };
    }
    return Response(404);
  }

  Future<Response> _readFile(String name) async {
    final file = _resolve(name);
    // FileSystemEntity.type follows symlinks, so a link to a regular file counts as one.
    if (file == null || await FileSystemEntity.type(file) != FileSystemEntityType.file) {
      return Response(404);
    }
    try {
      return Response(200)..setBody('application/octet-stream', await File(file).readAsBytes());
    } on PathNotFoundException {
      return Response(404); // deleted just now
    }
  }

  Future<Response> _writeFile(String name, List<int> content) async {
    final file = _resolve(name);
    if (file == null || await FileSystemEntity.isDirectory(file)) {
      return Response(403);
    }
    await File(file).parent.create(recursive: true);
    await File(file).writeAsBytes(content);
    return Response(201);
  }

  /// Maps a name from the URL to a file in the directory. Returns null for
  /// names that would escape it, like "../../etc/passwd".
  String? _resolve(String name) {
    final decoded = _percentDecode(name);
    if (decoded == null || decoded.isEmpty || decoded.contains('\u0000')) {
      return null;
    }
    final root = _root!;
    // An absolute name replaces the directory rather than joining onto it, and then fails the check below.
    final file = File(decoded).isAbsolute ? _normalize(decoded) : _normalize(decoded, root);
    final inside = file.length > root.length && Iterable.generate(root.length).every((i) => file[i] == root[i]);
    return inside ? _join(file) : null;
  }

  /// Splits [path] into segments on top of [base], dropping "." and empty
  /// segments and letting ".." remove the one before it. Purely textual, like
  /// Java's Path.normalize: symlinks aren't looked at.
  static List<String> _normalize(String path, [List<String> base = const []]) {
    final segments = [...base];
    for (final segment in path.split(_separators)) {
      if (segment.isEmpty || segment == '.') {
        continue;
      }
      if (segment == '..') {
        if (segments.isNotEmpty) {
          segments.removeLast();
        }
      } else {
        segments.add(segment);
      }
    }
    return segments;
  }

  /// The inverse of [_normalize] for an absolute path. On Windows the first segment is the drive, like "C:".
  static String _join(List<String> segments) =>
      Platform.isWindows ? segments.join(r'\') : '/${segments.join('/')}';

  /// Turns %2F and friends back into characters. Returns null if an escape is broken.
  /// Names without escapes go through the UTF-8 decode too, or a raw "é" would become "Ã©".
  static String? _percentDecode(String text) {
    final out = <int>[];
    for (var i = 0; i < text.length; i++) {
      final c = text.codeUnitAt(i);
      if (c == 0x25) {
        if (i + 2 >= text.length) {
          return null;
        }
        final high = int.tryParse(text[i + 1], radix: 16);
        final low = int.tryParse(text[i + 2], radix: 16);
        if (high == null || low == null) {
          return null;
        }
        out.add(high << 4 | low);
        i += 2;
      } else {
        out.add(c & 0xFF); // the target was decoded as Latin-1, so this is the original byte
      }
    }
    return utf8.decode(out, allowMalformed: true);
  }

  static Response _notAllowed(String allowed) => Response(405)..setHeader('Allow', allowed);

  /// Picks gzip if the client's Accept-Encoding lists it, like "deflate, gzip;q=0.8".
  /// A q of 0 means "not this one".
  static bool acceptsGzip(Request request) {
    final accepted = request.header('Accept-Encoding');
    if (accepted == null) {
      return false;
    }
    for (final entry in accepted.split(',')) {
      final parts = entry.split(';');
      if (parts[0].trim().toLowerCase() != 'gzip') {
        continue;
      }
      for (final parameter in parts.skip(1).map((p) => p.trim().toLowerCase())) {
        if (parameter.startsWith('q=')) {
          final q = double.tryParse(parameter.substring(2));
          return q != null && q > 0;
        }
      }
      return true;
    }
    return false;
  }
}
