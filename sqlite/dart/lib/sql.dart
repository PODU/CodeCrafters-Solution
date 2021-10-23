import 'values.dart';

sealed class Expr {}

final class Column extends Expr {
  Column(this.name);

  final String name;
}

final class Literal extends Expr {
  Literal(this.value);

  final Object? value;
}

final class Binary extends Expr {
  Binary(this.operator, this.left, this.right);

  final String operator;
  final Expr left;
  final Expr right;
}

final class CountStar extends Expr {}

final class Star extends Expr {}

class Select {
  Select(this.columns, this.table, this.where, this.limit);

  final List<Expr> columns;
  final String table;
  final Expr? where;
  final int? limit;
}

/// The columns of a table, in the order they're stored, with their declared
/// types ("" if none). [rowidAlias] is the INTEGER PRIMARY KEY column, or -1.
/// That column is stored as NULL, because its real value is the rowid.
class CreateTable {
  CreateTable(this.name, this.columns, this.types, this.rowidAlias);

  final String name;
  final List<String> columns;
  final List<String> types;
  final int rowidAlias;

  /// SQLite stores a whole-number REAL as an integer to save space, and
  /// turns it back into a REAL when reading. A column has REAL affinity
  /// when its type mentions REAL, FLOA or DOUB, and not INT.
  /// https://www.sqlite.org/datatype3.html#determination_of_column_affinity
  bool isReal(int column) {
    final type = types[column].toUpperCase();
    if (type.contains('INT') ||
        type.contains('CHAR') ||
        type.contains('CLOB') ||
        type.contains('TEXT') ||
        type.contains('BLOB')) {
      return false;
    }
    return type.contains('REAL') || type.contains('FLOA') || type.contains('DOUB');
  }
}

/// [partial] means the index has a WHERE clause of its own, so it only covers some rows.
class CreateIndex {
  CreateIndex(this.name, this.table, this.columns, this.partial);

  final String name;
  final String table;
  final List<String> columns;
  final bool partial;
}

/// Names and keywords are compared without regard to case.
bool sameName(String a, String b) => a.toLowerCase() == b.toLowerCase();

enum _Kind { word, quoted, string, number, symbol, end }

/// [_Kind.word] is a keyword or a bare name, [_Kind.quoted] a name in "", `` or [] quotes.
class _Token {
  _Token(this.kind, this.text);

  final _Kind kind;
  final String text;

  bool matches(String keyword) => (kind == _Kind.word || kind == _Kind.symbol) && sameName(text, keyword);

  bool get isName => kind == _Kind.word || kind == _Kind.quoted;
}

final _whitespace = RegExp(r'\s');
final _letter = RegExp(r'\p{L}', unicode: true);
final _digit = RegExp(r'\p{Nd}', unicode: true);

bool _isLetter(String c) => _letter.hasMatch(c);

bool _isDigit(String c) => _digit.hasMatch(c);

bool _isLetterOrDigit(String c) => _isLetter(c) || _isDigit(c);

List<_Token> _tokenize(String sql) {
  final tokens = <_Token>[];
  var i = 0;
  while (i < sql.length) {
    final c = sql[i];
    if (_whitespace.hasMatch(c)) {
      i++;
    } else if (sql.startsWith('--', i)) {
      final end = sql.indexOf('\n', i);
      i = end < 0 ? sql.length : end;
    } else if (c == "'" || c == '"' || c == '`' || c == '[') {
      final close = c == '[' ? ']' : c;
      final text = StringBuffer();
      i++;
      while (true) {
        if (i >= sql.length) {
          throw FormatException('unterminated $c in: $sql');
        }
        final d = sql[i++];
        if (d == close) {
          // A doubled quote stands for one quote character.
          if (close != ']' && i < sql.length && sql[i] == close) {
            text.write(close);
            i++;
            continue;
          }
          break;
        }
        text.write(d);
      }
      tokens.add(_Token(c == "'" ? _Kind.string : _Kind.quoted, text.toString()));
    } else if (_isDigit(c) || (c == '.' && i + 1 < sql.length && _isDigit(sql[i + 1]))) {
      final start = i;
      while (i < sql.length && (_isLetterOrDigit(sql[i]) || sql[i] == '.')) {
        i++;
      }
      tokens.add(_Token(_Kind.number, sql.substring(start, i)));
    } else if (_isLetter(c) || c == '_') {
      final start = i;
      while (i < sql.length && (_isLetterOrDigit(sql[i]) || sql[i] == '_' || sql[i] == r'$')) {
        i++;
      }
      tokens.add(_Token(_Kind.word, sql.substring(start, i)));
    } else {
      final two = i + 1 < sql.length ? sql.substring(i, i + 2) : '';
      if (const ['<=', '>=', '<>', '!=', '=='].contains(two)) {
        tokens.add(_Token(_Kind.symbol, two));
        i += 2;
      } else {
        tokens.add(_Token(_Kind.symbol, c));
        i++;
      }
    }
  }
  tokens.add(_Token(_Kind.end, ''));
  return tokens;
}

/// A small hand-written SQL parser. It knows SELECT ... FROM ... WHERE ... LIMIT,
/// plus enough of CREATE TABLE and CREATE INDEX to read the schema.
/// Mistakes come out as a [FormatException].
class Sql {
  Sql._(String sql) : _tokens = _tokenize(sql);

  static const _columnConstraints = [
    'CONSTRAINT',
    'PRIMARY',
    'NOT',
    'NULL',
    'UNIQUE',
    'CHECK',
    'DEFAULT',
    'COLLATE',
    'REFERENCES',
    'GENERATED',
    'AS'
  ];

  final List<_Token> _tokens;
  int _position = 0;

  static Select parseSelect(String sql) {
    final parser = Sql._(sql);
    final select = parser._select();
    parser._finish();
    return select;
  }

  static CreateTable parseCreateTable(String sql) => Sql._(sql)._createTable();

  static CreateIndex parseCreateIndex(String sql) => Sql._(sql)._createIndex();

  Select _select() {
    _expect('SELECT');
    final columns = <Expr>[];
    do {
      columns.add(_resultColumn());
    } while (_accept(','));
    _expect('FROM');
    final table = _name();

    Expr? where;
    if (_accept('WHERE')) {
      where = _expression();
    }
    int? limit;
    if (_accept('LIMIT')) {
      final text = _expectKind(_Kind.number).text;
      limit = int.tryParse(text);
      if (limit == null || !RegExp(r'^[0-9]+$').hasMatch(text)) {
        throw FormatException('bad LIMIT: $text');
      }
    }
    return Select(columns, table, where, limit);
  }

  Expr _resultColumn() {
    if (_accept('*')) {
      return Star();
    }
    if (_peek().matches('COUNT') && _tokens[_position + 1].matches('(')) {
      _position += 2;
      _expect('*');
      _expect(')');
      return CountStar();
    }
    final column = _expression();
    if (_accept('AS')) {
      _name(); // aliases don't show up in the output, so there's nothing to keep
    }
    return column;
  }

  // Precedence, loosest first: OR, AND, comparisons.

  Expr _expression() {
    var left = _and();
    while (_accept('OR')) {
      left = Binary('OR', left, _and());
    }
    return left;
  }

  Expr _and() {
    var left = _comparison();
    while (_accept('AND')) {
      left = Binary('AND', left, _comparison());
    }
    return left;
  }

  Expr _comparison() {
    final left = _primary();
    for (final operator in const ['=', '==', '!=', '<>', '<=', '>=', '<', '>']) {
      if (_accept(operator)) {
        final normalized = switch (operator) {
          '==' => '=',
          '<>' => '!=',
          _ => operator,
        };
        return Binary(normalized, left, _primary());
      }
    }
    return left;
  }

  Expr _primary() {
    final token = _peek();
    if (_accept('(')) {
      final inner = _expression();
      _expect(')');
      return inner;
    }
    if (_accept('-')) {
      return Literal(-_number(_expectKind(_Kind.number).text));
    }
    if (token.kind == _Kind.string) {
      _position++;
      return Literal(token.text);
    }
    if (token.kind == _Kind.number) {
      _position++;
      return Literal(_number(token.text));
    }
    if (_accept('NULL')) {
      return Literal(null);
    }
    var column = _name();
    if (_accept('.')) {
      column = _name(); // table.column: there's only ever one table, so drop its name
    }
    return Column(column);
  }

  static num _number(String text) => Values.parseNumber(text) ?? (throw FormatException('not a number: $text'));

  /// CREATE TABLE name (column type constraints..., table constraints...)
  /// Constraints are skipped, except to spot the INTEGER PRIMARY KEY.
  CreateTable _createTable() {
    _expect('CREATE');
    if (!_accept('TEMP')) {
      _accept('TEMPORARY');
    }
    _expect('TABLE');
    _skipIfNotExists();
    final name = _qualifiedName();
    _expect('(');

    final columns = <String>[];
    final types = <String>[];
    var rowidAlias = -1;
    final integerColumns = <String>[];
    do {
      final definition = _definitionTokens();
      final first = definition.first;
      if (first.matches('CONSTRAINT') ||
          first.matches('PRIMARY') ||
          first.matches('UNIQUE') ||
          first.matches('CHECK') ||
          first.matches('FOREIGN')) {
        // A table constraint. PRIMARY KEY (x) makes x the rowid, if x is an INTEGER column.
        if (first.matches('PRIMARY') && definition.length == 5 && integerColumns.contains(definition[3].text)) {
          rowidAlias = columns.indexOf(definition[3].text);
        }
        continue;
      }
      columns.add(first.text);
      types.add(_declaredType(definition));
      final integerType = definition.length > 1 && definition[1].matches('INTEGER');
      if (integerType) {
        integerColumns.add(first.text);
      }
      for (var i = 1; i + 1 < definition.length; i++) {
        if (integerType &&
            definition[i].matches('PRIMARY') &&
            definition[i + 1].matches('KEY') &&
            !(i + 2 < definition.length && definition[i + 2].matches('DESC'))) {
          rowidAlias = columns.length - 1;
        }
      }
    } while (_accept(','));
    return CreateTable(name, columns, types, rowidAlias);
  }

  /// The words after a column's name and before its first constraint, like "VARCHAR ( 20 )".
  static String _declaredType(List<_Token> definition) {
    final type = <String>[];
    for (final token in definition.skip(1)) {
      if (_columnConstraints.any(token.matches)) {
        break;
      }
      type.add(token.text);
    }
    return type.join(' ');
  }

  /// The tokens of one column or constraint definition, up to the comma or bracket that ends it.
  List<_Token> _definitionTokens() {
    final definition = <_Token>[];
    var depth = 0;
    while (true) {
      final token = _peek();
      if (token.kind == _Kind.end) {
        throw const FormatException('CREATE TABLE ended early');
      }
      if (depth == 0 && (token.matches(',') || token.matches(')'))) {
        if (definition.isEmpty) {
          throw const FormatException('empty column definition');
        }
        return definition;
      }
      if (token.matches('(')) {
        depth++;
      } else if (token.matches(')')) {
        depth--;
      }
      definition.add(token);
      _position++;
    }
  }

  /// CREATE [UNIQUE] INDEX [IF NOT EXISTS] name ON table (column [COLLATE x] [ASC|DESC], ...)
  CreateIndex _createIndex() {
    _expect('CREATE');
    _accept('UNIQUE');
    _expect('INDEX');
    _skipIfNotExists();
    final name = _qualifiedName();
    _expect('ON');
    final table = _name();
    _expect('(');
    final columns = <String>[];
    do {
      columns.add(_name());
      if (_accept('COLLATE')) {
        _name();
      }
      if (!_accept('ASC')) {
        _accept('DESC');
      }
    } while (_accept(','));
    _expect(')');
    return CreateIndex(name, table, columns, _accept('WHERE'));
  }

  void _skipIfNotExists() {
    if (_accept('IF')) {
      _expect('NOT');
      _expect('EXISTS');
    }
  }

  /// A name, possibly with a schema in front of it, as in main.apples.
  String _qualifiedName() {
    var name = _name();
    if (_accept('.')) {
      name = _name();
    }
    return name;
  }

  _Token _peek() => _tokens[_position];

  bool _accept(String text) {
    if (_peek().matches(text)) {
      _position++;
      return true;
    }
    return false;
  }

  void _expect(String text) {
    if (!_accept(text)) {
      throw _error('expected ${text.toUpperCase()}');
    }
  }

  _Token _expectKind(_Kind kind) {
    final token = _peek();
    if (token.kind != kind) {
      throw _error('expected a ${kind.name}');
    }
    _position++;
    return token;
  }

  String _name() {
    final token = _peek();
    if (!token.isName && token.kind != _Kind.string) {
      throw _error('expected a name');
    }
    _position++;
    return token.text;
  }

  void _finish() {
    _accept(';');
    if (_peek().kind != _Kind.end) {
      throw _error('unexpected text');
    }
  }

  FormatException _error(String message) {
    final token = _peek();
    final near = token.kind == _Kind.end ? 'the end' : '"${token.text}"';
    return FormatException('$message near $near');
  }
}
