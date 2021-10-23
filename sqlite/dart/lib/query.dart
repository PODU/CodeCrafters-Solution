import 'btree.dart';
import 'database.dart';
import 'records.dart';
import 'sql.dart';
import 'values.dart';

/// Thrown for mistakes in the query itself, like a table that doesn't exist.
class QueryException implements Exception {
  QueryException(this.message);

  final String message;

  @override
  String toString() => 'QueryException: $message';
}

/// Runs a SELECT against one table, using an index when the WHERE clause allows it.
class Query {
  Query(this._database) : _btree = BTree(_database);

  final Database _database;
  final BTree _btree;

  void run(Select select, StringSink out) {
    final schema = _database.schema();
    final table = schema.firstWhere(
      (entry) => entry.type == 'table' && sameName(entry.tableName, select.table),
      orElse: () => throw QueryException('no such table: ${select.table}'),
    );
    final definition = Sql.parseCreateTable(table.sql!);

    final columns = _expandStar(select.columns, definition);
    for (final column in columns) {
      _checkColumns(column, definition);
    }
    final where = select.where;
    if (where != null) {
      _checkColumns(where, definition);
    }

    // COUNT(*) on its own: no need to look at the rows themselves.
    final counting = columns.any((column) => column is CountStar);
    if (counting && columns.length > 1) {
      throw QueryException("COUNT(*) can't be mixed with other columns here");
    }
    if (counting && where == null) {
      out.write('${_btree.countRows(table.rootPage)}\n');
      return;
    }

    var count = 0;
    final limit = select.limit;
    final output = StringBuffer();
    _forEachCandidate(schema, table, where, (rowid, payload) {
      if (limit != null && count >= limit) {
        return;
      }
      final row = _Row(rowid, Records.decode(payload, _database.textEncoding), definition);
      if (where != null && !_isTrue(_evaluate(where, row))) {
        return;
      }
      count++;
      if (!counting) {
        output
          ..write(columns.map((column) => Values.format(_evaluate(column, row))).join('|'))
          ..write('\n');
      }
    });
    out.write(counting ? '$count\n' : output);
  }

  /// Visits the rows that might match. With an index on a column the WHERE
  /// clause pins to one value, that's only the rows the index points at.
  /// Otherwise it's every row in the table.
  void _forEachCandidate(List<SchemaEntry> schema, SchemaEntry table, Expr? where, RowVisitor visitor) {
    for (final entry in schema) {
      final sql = entry.sql;
      if (entry.type != 'index' || sql == null || !sameName(entry.tableName, table.tableName)) {
        continue; // indexes without SQL are SQLite's own, for UNIQUE constraints
      }
      final CreateIndex index;
      try {
        index = Sql.parseCreateIndex(sql);
      } on FormatException {
        continue; // an index on an expression, which the parser doesn't follow
      }
      final key = index.partial ? null : _equalityKey(where, index.columns.first);
      if (key == null) {
        continue;
      }
      final rowids = <int>[];
      _btree.searchIndex(entry.rootPage, key, rowids.add);
      for (final rowid in rowids) {
        final payload = _btree.findRow(table.rootPage, rowid);
        if (payload != null) {
          visitor(rowid, payload);
        }
      }
      return;
    }
    _btree.scanTable(table.rootPage, visitor);
  }

  /// If every matching row must have column = some literal, returns that literal.
  /// That holds for "column = literal" on its own, or as one side of an AND.
  static String? _equalityKey(Expr? where, String column) {
    if (where is! Binary) {
      return null;
    }
    if (where.operator == 'AND') {
      return _equalityKey(where.left, column) ?? _equalityKey(where.right, column);
    }
    if (where.operator != '=') {
      return null;
    }
    // Text keys only: the index stores numbers and text differently, and a
    // numeric literal against a text column would need type conversions.
    return switch ((where.left, where.right)) {
      (Column(:final name), Literal(value: final String value)) when sameName(name, column) => value,
      (Literal(value: final String value), Column(:final name)) when sameName(name, column) => value,
      _ => null,
    };
  }

  static List<Expr> _expandStar(List<Expr> columns, CreateTable definition) => [
        for (final column in columns)
          if (column is Star) ...definition.columns.map(Column.new) else column,
      ];

  static void _checkColumns(Expr expr, CreateTable definition) {
    switch (expr) {
      case Column(:final name):
        if (_Row.indexOf(definition, name) < 0 && !_isRowidName(name)) {
          throw QueryException('no such column: $name');
        }
      case Binary(:final left, :final right):
        _checkColumns(left, definition);
        _checkColumns(right, definition);
      case Literal() || CountStar() || Star():
        break;
    }
  }

  static bool _isRowidName(String name) {
    final lower = name.toLowerCase();
    return lower == 'rowid' || lower == 'oid' || lower == '_rowid_';
  }

  /// Booleans come out as 1, 0 or null (unknown), as in SQL.
  static Object? _evaluate(Expr expr, _Row row) => switch (expr) {
        Column(:final name) => row.get(name),
        Literal(:final value) => value,
        Binary(operator: 'AND', :final left, :final right) => _and(left, right, row),
        Binary(operator: 'OR', :final left, :final right) => _or(left, right, row),
        Binary(:final operator, :final left, :final right) =>
          _compare(operator, _evaluate(left, row), _evaluate(right, row)),
        CountStar() || Star() => throw StateError("can't evaluate $expr per row"),
      };

  static int? _and(Expr left, Expr right, _Row row) {
    final a = _evaluate(left, row);
    if (a != null && !_isTrue(a)) {
      return 0;
    }
    final b = _evaluate(right, row);
    if (b != null && !_isTrue(b)) {
      return 0;
    }
    return a == null || b == null ? null : 1;
  }

  static int? _or(Expr left, Expr right, _Row row) {
    final a = _evaluate(left, row);
    if (_isTrue(a)) {
      return 1;
    }
    final b = _evaluate(right, row);
    if (_isTrue(b)) {
      return 1;
    }
    return a == null || b == null ? null : 0;
  }

  static int? _compare(String operator, Object? a, Object? b) {
    if (a == null || b == null) {
      return null; // anything compared with NULL is unknown
    }
    final comparison = Values.compareLoosely(a, b);
    final result = switch (operator) {
      '=' => comparison == 0,
      '!=' => comparison != 0,
      '<' => comparison < 0,
      '<=' => comparison <= 0,
      '>' => comparison > 0,
      '>=' => comparison >= 0,
      _ => throw StateError('unknown operator $operator'),
    };
    return result ? 1 : 0;
  }

  static bool _isTrue(Object? value) => switch (value) {
        null => false,
        num n => n != 0,
        String s => (Values.parseDouble(s.trim()) ?? 0) != 0,
        _ => false,
      };
}

/// One decoded row, with the INTEGER PRIMARY KEY column filled in from the rowid.
class _Row {
  _Row(this.rowid, this.values, this.definition);

  final int rowid;
  final List<Object?> values;
  final CreateTable definition;

  static int indexOf(CreateTable definition, String name) =>
      definition.columns.indexWhere((column) => sameName(column, name));

  Object? get(String name) {
    final index = indexOf(definition, name);
    if (index < 0) {
      return rowid; // _checkColumns already made sure this is rowid, oid or _rowid_
    }
    if (index == definition.rowidAlias) {
      return rowid;
    }
    // Rows written before an ALTER TABLE ADD COLUMN are short the new columns.
    final value = index < values.length ? values[index] : null;
    if (value is int && definition.isReal(index)) {
      return value.toDouble();
    }
    return value;
  }
}
