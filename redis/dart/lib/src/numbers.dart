/// Number parsing and printing that behaves like the Java reference.
library;

final _integerPattern = RegExp(r'^[+-]?[0-9]+$');

/// Like Java's Long.parseLong: an optional sign and decimal digits, nothing
/// else. Throws [FormatException] otherwise, including on 64-bit overflow.
int parseLong(String text) {
  if (!_integerPattern.hasMatch(text)) {
    throw FormatException('not an integer', text);
  }
  return int.parse(text);
}

/// Like Java's Integer.parseInt: the same as [parseLong], but 32 bits.
int parseInt32(String text) {
  final value = parseLong(text);
  if (value < -0x80000000 || value > 0x7FFFFFFF) {
    throw FormatException('out of 32-bit range', text);
  }
  return value;
}

/// Like Java's Double.parseDouble, but returns null instead of throwing.
double? parseDouble(String text) => double.tryParse(text.trim());

/// Prints a double the way Redis does: no exponent, no trailing ".0", and just
/// enough digits to read back the same number. Geo scores like
/// 3663832614298053 have to come out whole, not as 3.663832614298053e15.
String formatNumber(double value) {
  if (value.isInfinite) {
    return value > 0 ? 'inf' : '-inf';
  }
  if (value.isNaN) {
    return 'nan';
  }
  if (value == value.roundToDouble() && value.abs() < 1e17) {
    return value.toInt().toString();
  }
  return _plainNotation(value.toString());
}

/// Turns Dart's shortest round-trip repr (which may use an exponent, like
/// 1.5e-7) into plain notation with no trailing zeros.
String _plainNotation(String repr) {
  var text = repr;
  final negative = text.startsWith('-');
  if (negative) {
    text = text.substring(1);
  }
  var exponent = 0;
  final e = text.indexOf(RegExp('[eE]'));
  if (e >= 0) {
    exponent = int.parse(text.substring(e + 1));
    text = text.substring(0, e);
  }
  final dot = text.indexOf('.');
  final String digits;
  var point = 0;
  if (dot < 0) {
    digits = text;
    point = text.length;
  } else {
    digits = text.substring(0, dot) + text.substring(dot + 1);
    point = dot;
  }
  point += exponent;

  String whole;
  String fraction;
  if (point <= 0) {
    whole = '0';
    fraction = ('0' * -point) + digits;
  } else if (point >= digits.length) {
    whole = digits + ('0' * (point - digits.length));
    fraction = '';
  } else {
    whole = digits.substring(0, point);
    fraction = digits.substring(point);
  }
  whole = whole.replaceFirst(RegExp(r'^0+(?=[0-9])'), '');
  fraction = fraction.replaceFirst(RegExp(r'0+$'), '');
  final result = fraction.isEmpty ? whole : '$whole.$fraction';
  return negative && result != '0' ? '-$result' : result;
}
