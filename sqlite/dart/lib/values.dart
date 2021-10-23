import 'dart:convert';
import 'dart:typed_data';

/// Comparing, parsing and printing column values (null, int, double, String or Uint8List).
abstract final class Values {
  static final _integer = RegExp(r'^[+-]?[0-9]+$');
  static final _real = RegExp(r'^[+-]?(NaN|Infinity|([0-9]+\.?[0-9]*|\.[0-9]+)([eE][+-]?[0-9]+)?)[fFdD]?$');

  /// SQLite's sort order: NULL, then numbers, then text, then blobs. Text
  /// compares byte by byte as UTF-8, which is the default BINARY collation.
  static int compare(Object? a, Object? b) {
    final classA = _sortClass(a);
    final classB = _sortClass(b);
    if (classA != classB) {
      return classA.compareTo(classB);
    }
    return switch (a) {
      null => 0,
      int x when b is int => x.compareTo(b),
      num x => x.toDouble().compareTo((b as num).toDouble()),
      String x => _compareBytes(utf8.encode(x), utf8.encode(b as String)),
      Uint8List x => _compareBytes(x, b as Uint8List),
      _ => throw StateError("can't compare $a"),
    };
  }

  static int _sortClass(Object? value) => switch (value) {
        null => 0,
        num() => 1,
        String() => 2,
        _ => 3,
      };

  static int _compareBytes(List<int> a, List<int> b) {
    for (var i = 0; i < a.length && i < b.length; i++) {
      if (a[i] != b[i]) {
        return a[i].compareTo(b[i]);
      }
    }
    return a.length.compareTo(b.length);
  }

  /// Comparison for WHERE. Like SQLite comparing a text column with a number,
  /// text that looks like a number is compared as one.
  static int compareLoosely(Object a, Object b) {
    if (a is num && b is String) {
      return compare(a, parseNumber(b.trim()) ?? b);
    }
    if (a is String && b is num) {
      return compare(parseNumber(a.trim()) ?? a, b);
    }
    return compare(a, b);
  }

  /// An int if [text] is a whole number that fits in 64 bits, otherwise a
  /// double, or null if it isn't a number at all.
  static num? parseNumber(String text) => (_integer.hasMatch(text) ? int.tryParse(text) : null) ?? parseDouble(text);

  /// Accepts digits with an optional point and exponent, NaN and Infinity.
  /// Unlike double.tryParse, no hex and no surrounding spaces.
  static double? parseDouble(String text) {
    if (!_real.hasMatch(text)) {
      return null;
    }
    var digits = text.replaceFirst(RegExp(r'[fFdD]$'), '');
    final negative = digits.startsWith('-');
    if (digits.startsWith('+') || negative) {
      digits = digits.substring(1);
    }
    final value = switch (digits) {
      'NaN' => double.nan,
      'Infinity' => double.infinity,
      _ => double.parse(digits),
    };
    return negative ? -value : value;
  }

  /// Formats a value the way the sqlite3 shell prints it: NULL as nothing at all.
  static String format(Object? value) => switch (value) {
        null => '',
        double d => _formatReal(d),
        Uint8List blob => utf8.decode(blob, allowMalformed: true),
        _ => value.toString(),
      };

  static String _formatReal(double d) {
    if (d.isInfinite) {
      return d > 0 ? 'Inf' : '-Inf';
    }
    if (d.isNaN) {
      throw const FormatException('Infinite or NaN');
    }
    // Whole numbers keep a ".0", as in SQLite.
    if (d == d.roundToDouble() && d.abs() < 1e15) {
      return '${d.toInt()}.0';
    }
    return _shortest(d);
  }

  /// The fewest digits that still give back the same double, written out the
  /// way my Java solution's BigDecimal did it: plain unless the number is
  /// tiny (as in 1.5E-7) or a whole number of 1E+15 or more.
  static String _shortest(double d) {
    final sign = d < 0 ? '-' : '';
    // "1.5e-7": the shortest digits, with a point after the first one.
    final exponential = d.abs().toStringAsExponential();
    final e = exponential.indexOf('e');
    var digits = exponential.substring(0, e).replaceFirst('.', '');
    final exponent = int.parse(exponential.substring(e + 1));
    final magnitude = d.abs();
    if (digits.length == 1 && (magnitude < 1e-3 || magnitude >= 1e7)) {
      digits += '0'; // as in "1.0E-7", where there's only one digit
    }

    // The value is digits * 10^-scale.
    final scale = digits.length - 1 - exponent;
    if (scale >= 0 && exponent >= -6) {
      if (scale == 0) {
        return '$sign$digits';
      }
      if (digits.length > scale) {
        return '$sign${digits.substring(0, digits.length - scale)}.${digits.substring(digits.length - scale)}';
      }
      return '${sign}0.${'0' * (scale - digits.length)}$digits';
    }
    final rest = digits.length > 1 ? '.${digits.substring(1)}' : '';
    return '$sign${digits[0]}${rest}E${exponent >= 0 ? '+' : ''}$exponent';
  }
}
