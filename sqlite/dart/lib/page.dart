import 'dart:typed_data';

import 'cursor.dart';

/// One b-tree page. The page header comes first, then an array of 2-byte
/// pointers to the cells, which live at the far end of the page.
/// Page 1 is special: the 100-byte file header sits in front of its page header.
class Page {
  Page(this.number, this.data) : _header = number == 1 ? 100 : 0;

  static const interiorIndex = 0x02;
  static const interiorTable = 0x05;
  static const leafIndex = 0x0A;
  static const leafTable = 0x0D;

  final int number;
  final Uint8List data;
  final int _header;

  int get type => data[_header];

  bool get isLeaf => type == leafTable || type == leafIndex;

  int get cellCount => Cursor(data, _header + 3).u16();

  /// Interior pages point at one more child than they have cells: the right-most one.
  int get rightMostPointer => Cursor(data, _header + 8).u32();

  /// Where cell [i] starts, counted from the start of the page (even on page 1).
  int cellOffset(int i) {
    final headerSize = isLeaf ? 8 : 12;
    return Cursor(data, _header + headerSize + 2 * i).u16();
  }

  Cursor cell(int i) => Cursor(data, cellOffset(i));
}
