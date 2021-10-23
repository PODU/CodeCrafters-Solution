import 'dart:math';
import 'dart:typed_data';

import 'cursor.dart';
import 'database.dart';
import 'records.dart';
import 'values.dart';

typedef RowVisitor = void Function(int rowid, Uint8List payload);

/// Walks the b-trees that hold tables and indexes.
///
/// Tables are b+trees keyed by rowid: the rows live in the leaves, and interior
/// cells hold a child page plus the largest rowid in that child. Index entries
/// live in interior cells as well as leaves, so a search has to look at both.
class BTree {
  BTree(this._database);

  final Database _database;

  /// Visits every row of a table, in rowid order.
  void scanTable(int rootPage, RowVisitor visitor) {
    final page = _database.page(rootPage);
    for (var i = 0; i < page.cellCount; i++) {
      final cell = page.cell(i);
      if (page.isLeaf) {
        final size = cell.varint();
        final rowid = cell.varint();
        visitor(rowid, _readPayload(cell, size, true));
      } else {
        scanTable(cell.u32(), visitor);
      }
    }
    if (!page.isLeaf) {
      scanTable(page.rightMostPointer, visitor);
    }
  }

  /// Counts rows without decoding any of them.
  int countRows(int rootPage) {
    final page = _database.page(rootPage);
    if (page.isLeaf) {
      return page.cellCount;
    }
    var count = countRows(page.rightMostPointer);
    for (var i = 0; i < page.cellCount; i++) {
      count += countRows(page.cell(i).u32());
    }
    return count;
  }

  Uint8List? findRow(int rootPage, int rowid) {
    var page = _database.page(rootPage);
    while (!page.isLeaf) {
      // The row is under the first cell whose key is at least the rowid,
      // or under the right-most pointer if every key is smaller.
      var child = page.rightMostPointer;
      var low = 0;
      var high = page.cellCount - 1;
      while (low <= high) {
        final middle = (low + high) >> 1;
        final cell = page.cell(middle);
        final leftChild = cell.u32();
        if (cell.varint() >= rowid) {
          child = leftChild;
          high = middle - 1;
        } else {
          low = middle + 1;
        }
      }
      page = _database.page(child);
    }

    var low = 0;
    var high = page.cellCount - 1;
    while (low <= high) {
      final middle = (low + high) >> 1;
      final cell = page.cell(middle);
      final size = cell.varint();
      final key = cell.varint();
      if (key == rowid) {
        return _readPayload(cell, size, true);
      } else if (key < rowid) {
        low = middle + 1;
      } else {
        high = middle - 1;
      }
    }
    return null;
  }

  /// Hands over the rowid of every index entry whose first column equals [key].
  /// Entries are sorted, so whole subtrees that are all too small or all too
  /// big get skipped without being read.
  void searchIndex(int rootPage, Object key, void Function(int rowid) rowids) {
    final page = _database.page(rootPage);
    for (var i = 0; i < page.cellCount; i++) {
      final cell = page.cell(i);
      final leftChild = page.isLeaf ? 0 : cell.u32();
      final size = cell.varint();
      final entry = Records.decode(_readPayload(cell, size, false), _database.textEncoding);
      final comparison = Values.compare(entry[0], key);
      if (comparison < 0) {
        continue; // this entry, and everything to its left, is too small
      }
      if (!page.isLeaf) {
        searchIndex(leftChild, key, rowids);
      }
      if (comparison > 0) {
        return; // everything from here on is too big
      }
      rowids(entry.last as int); // the last column of an index entry is the rowid
    }
    if (!page.isLeaf) {
      searchIndex(page.rightMostPointer, key, rowids);
    }
  }

  /// Reads a cell's payload. A payload too big for its page keeps only its
  /// first part here. The rest goes in a chain of overflow pages, each of
  /// which starts with the number of the next one.
  Uint8List _readPayload(Cursor cell, int size, bool tableLeaf) {
    final usable = _database.usableSize;
    final maxLocal = tableLeaf ? usable - 35 : (usable - 12) * 64 ~/ 255 - 23;
    if (size <= maxLocal) {
      return cell.take(size);
    }

    // How much stays on the page comes from this formula in the file format docs.
    final minLocal = (usable - 12) * 32 ~/ 255 - 23;
    var local = minLocal + (size - minLocal) % (usable - 4);
    if (local > maxLocal) {
      local = minLocal;
    }

    final payload = Uint8List(size);
    payload.setRange(0, local, cell.data, cell.position);
    var filled = local;
    var overflowPage = Cursor(cell.data, cell.position + local).u32();
    while (filled < size) {
      final overflow = _database.page(overflowPage);
      overflowPage = Cursor(overflow.data, 0).u32();
      final chunk = min(size - filled, usable - 4);
      payload.setRange(filled, filled + chunk, overflow.data, 4);
      filled += chunk;
    }
    return payload;
  }
}
