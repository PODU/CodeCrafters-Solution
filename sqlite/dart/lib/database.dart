import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'btree.dart';
import 'cursor.dart';
import 'page.dart';
import 'records.dart';

/// A row of sqlite_schema: one table, index, view or trigger.
class SchemaEntry {
  SchemaEntry(this.type, this.name, this.tableName, this.rootPage, this.sql);

  final String type;
  final String name;
  final String tableName;
  final int rootPage;
  final String? sql;
}

/// How the database stores text. It's set once, in the file header.
enum TextEncoding {
  utf8,
  utf16le,
  utf16be;

  String decode(Uint8List bytes) {
    if (this == utf8) {
      return const Utf8Decoder(allowMalformed: true).convert(bytes);
    }
    final units = <int>[];
    for (var i = 0; i + 1 < bytes.length; i += 2) {
      units.add(this == utf16le ? bytes[i] | (bytes[i + 1] << 8) : (bytes[i] << 8) | bytes[i + 1]);
    }
    if (bytes.length.isOdd) {
      units.add(0xFFFD); // half a character left over
    }
    return String.fromCharCodes(units);
  }
}

/// A SQLite database file, opened read-only. See https://www.sqlite.org/fileformat.html
class Database {
  Database._(this._file, this.pageSize, this.usableSize, this.textEncoding);

  static final _magic = ascii.encode('SQLite format 3\x00');

  /// Lookups by rowid keep coming back to the same few interior pages, so keep
  /// the most recently used pages around.
  static const _cacheSize = 256;

  final int pageSize;

  /// The page size minus the bytes some extensions reserve at the end of each page.
  final int usableSize;
  final TextEncoding textEncoding;

  final RandomAccessFile _file;
  // A map literal keeps insertion order, so the first key is the least recently used one.
  final _cache = <int, Page>{};

  static Database open(String path) {
    final file = File(path).openSync();
    try {
      final header = file.readSync(100);
      if (header.length < 100) {
        throw const FormatException('file is not a database');
      }
      for (var i = 0; i < _magic.length; i++) {
        if (header[i] != _magic[i]) {
          throw const FormatException('file is not a database');
        }
      }
      final size = Cursor(header, 16).u16();
      final pageSize = size == 1 ? 65536 : size; // 65536 doesn't fit in two bytes, so it's stored as 1
      final textEncoding = switch (Cursor(header, 56).u32()) {
        2 => TextEncoding.utf16le,
        3 => TextEncoding.utf16be,
        _ => TextEncoding.utf8,
      };
      return Database._(file, pageSize, pageSize - header[20], textEncoding);
    } catch (_) {
      file.closeSync();
      rethrow;
    }
  }

  /// Pages are numbered from 1.
  Page page(int number) {
    final cached = _cache.remove(number);
    if (cached != null) {
      _cache[number] = cached; // put it back at the end, as the most recently used
      return cached;
    }
    _file.setPositionSync((number - 1) * pageSize);
    final data = _file.readSync(pageSize);
    if (data.length < pageSize) {
      throw FileSystemException('page $number is past the end of the file', _file.path);
    }
    final page = Page(number, data);
    _cache[number] = page;
    if (_cache.length > _cacheSize) {
      _cache.remove(_cache.keys.first);
    }
    return page;
  }

  /// sqlite_schema is an ordinary table whose b-tree is rooted at page 1.
  List<SchemaEntry> schema() {
    final entries = <SchemaEntry>[];
    BTree(this).scanTable(1, (rowid, payload) {
      final row = Records.decode(payload, textEncoding);
      entries.add(SchemaEntry(
          row[0] as String, row[1] as String, row[2] as String, row[3] == null ? 0 : row[3] as int, row[4] as String?));
    });
    return entries;
  }

  void close() => _file.closeSync();
}
