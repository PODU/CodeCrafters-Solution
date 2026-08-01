import 'dart:convert';
import 'dart:io';

import 'output.dart';
import 'shell.dart';

/// Raw mode through stty. Dart's own `stdin.lineMode` leaves ISIG on, which would turn
/// Ctrl-C into a signal instead of a key, so stty sets exactly what we need. stty can't
/// inherit our stdin here, so it's pointed at the controlling terminal. Only used when
/// stdin is a terminal; the editor itself runs either way.
class _Terminal {
  final String? _original = stdin.hasTerminal ? _stty(['-g']) : null;

  void enterRawMode() {
    // -isig hands us Ctrl-C as a plain byte, so it can clear the line while editing.
    if (_original != null) _stty(['-icanon', '-echo', '-isig', 'min', '1', 'time', '0']);
  }

  void leaveRawMode() {
    final original = _original;
    if (original != null) _stty([original]);
  }

  static String? _stty(List<String> args) {
    try {
      final result = Process.runSync('stty', ['-F', '/dev/tty', ...args]);
      return result.exitCode == 0 ? (result.stdout as String).trim() : null;
    } on ProcessException {
      return null;
    }
  }
}

/// What TAB should do. If [replacement] is set it replaces `line[wordStart, cursor)`;
/// otherwise [choices] lists what the user could pick from (empty when nothing matched).
class Completion {
  final int wordStart;
  final String? replacement;
  final List<String> choices;

  Completion(this.wordStart, this.replacement, [this.choices = const []]);
}

/// Works out which word the cursor is on, reading quotes and escapes on the way.
class _WordUnderCursor {
  final List<String> earlier = [];
  String text = '';
  int start = 0;
  bool afterRedirection = false;

  _WordUnderCursor(String beforeCursor) {
    final current = StringBuffer();
    String? quote;
    void finish(int nextStart) {
      if (current.isNotEmpty) {
        if (!afterRedirection) earlier.add(current.toString());
        afterRedirection = false;
        current.clear();
      }
      start = nextStart;
    }

    for (var i = 0; i < beforeCursor.length; i++) {
      final c = beforeCursor[i];
      final next = i + 1 < beforeCursor.length ? beforeCursor[i + 1] : null;
      if (quote == "'") {
        if (c == "'") {
          quote = null;
        } else {
          current.write(c);
        }
      } else if (quote == '"') {
        if (c == '"') {
          quote = null;
        } else if (c == r'\' && next != null && '"\\\$`'.contains(next)) {
          current.write(next);
          i++;
        } else {
          current.write(c);
        }
      } else if (c == "'" || c == '"') {
        quote = c;
      } else if (c == r'\' && next != null) {
        current.write(next);
        i++;
      } else if (c.trim().isEmpty) {
        finish(i + 1);
      } else if (c == '|' || c == '&') {
        finish(i + 1);
        earlier.clear(); // a new command starts here
        afterRedirection = false;
      } else if (c == '>') {
        finish(i + 1);
        afterRedirection = true;
      } else {
        current.write(c);
      }
    }
    text = current.toString();
  }

  bool get inCommandPosition => earlier.isEmpty && !afterRedirection;
  String get command => earlier.isEmpty ? '' : earlier.first;
  String get previous => earlier.isEmpty ? '' : earlier.last;
}

const _charsToEscape = ' \t\'"\\\$&|<>;()*?#`!';

Completion complete(Shell shell, String line, int cursor) {
  final word = _WordUnderCursor(line.substring(0, cursor));
  if (word.inCommandPosition && !word.text.contains('/')) {
    final names = {...executablesStartingWith(word.text), ...builtinNames.where((n) => n.startsWith(word.text))};
    return _choose(word, '', {for (final n in names) n: false}, escape: true);
  }
  final script = word.afterRedirection ? null : shell.completionScripts[word.command];
  if (script != null && !word.inCommandPosition) {
    // bash's calling convention: the command, the word being completed and the word
    // before it. For `git <TAB>` the word before it is `git` itself.
    List<String> lines;
    try {
      final result = Process.runSync(script, [word.command, word.text, word.previous],
          workingDirectory: shell.cwd,
          environment: {'COMP_LINE': line, 'COMP_POINT': '${utf8.encode(line.substring(0, cursor)).length}'});
      lines = const LineSplitter().convert(result.stdout as String);
    } on ProcessException {
      lines = []; // a broken script is the same as having no suggestions
    }
    // Scripts answer with exact text, so it goes in as is.
    return _choose(word, '', {for (final l in lines.where((l) => l.trim().isNotEmpty)) l: false}, escape: false);
  }

  final slash = word.text.lastIndexOf('/');
  final directoryPart = word.text.substring(0, slash + 1);
  final prefix = word.text.substring(slash + 1);
  final home = shell.variable('HOME');
  final directory = directoryPart.startsWith('~/') && home != null
      ? '$home/${directoryPart.substring(2)}'
      : shell.resolve(directoryPart.isEmpty ? '.' : directoryPart);
  final candidates = <String, bool>{};
  try {
    for (final entry in Directory(directory).listSync()) {
      final name = entry.path.substring(entry.path.lastIndexOf('/') + 1);
      if (name.startsWith(prefix)) candidates[name] = FileSystemEntity.isDirectorySync(entry.path);
    }
  } on FileSystemException {
    // an unreadable or missing directory has nothing to offer
  }
  return _choose(word, directoryPart, candidates, escape: true);
}

/// One match is completed in full, several are completed as far as they agree, and
/// otherwise the user has a choice to make. [candidates] maps name to "is a directory".
Completion _choose(_WordUnderCursor word, String directoryPart, Map<String, bool> candidates, {required bool escape}) {
  final names = candidates.keys.toList()..sort();
  if (names.isEmpty) return Completion(word.start, null);
  if (names.length == 1) {
    final ending = candidates[names.first]! ? '/' : ' ';
    return Completion(word.start, _render(directoryPart + names.first, escape) + ending);
  }
  final typed = word.text.substring(directoryPart.length);
  // In sorted order the first and last names differ the most, so what they share,
  // everything in between shares too.
  final first = names.first, last = names.last;
  var common = 0;
  while (common < first.length && common < last.length && first[common] == last[common]) {
    common++;
  }
  if (common > typed.length && first.startsWith(typed)) {
    return Completion(word.start, _render(directoryPart + first.substring(0, common), escape));
  }
  return Completion(word.start, null, [for (final n in names) candidates[n]! ? '$n/' : n]);
}

String _render(String text, bool escape) =>
    escape ? text.split('').map((c) => _charsToEscape.contains(c) ? '\\$c' : c).join() : text;

/// A small stand-in for readline: typing, cursor keys, history and TAB completion.
class LineEditor {
  static const _ctrlA = 1, _ctrlC = 3, _ctrlD = 4, _ctrlE = 5, _backspace = 8, _tab = 9;
  static const _newline = 10, _return = 13, _ctrlU = 21, _escape = 27, _delete = 127;

  final Shell shell;
  final _Terminal _terminal = _Terminal();
  String _prompt = '';
  String _line = '';
  int _cursor = 0;

  LineEditor(this.shell);

  void _write(String text) => terminalOut.write(text);

  static String _left(int columns) => columns == 0 ? '' : '\x1b[${columns}D';

  /// One byte straight from stdin, or -1 at end of input.
  int _readByte() => stdin.readByteSync();

  void leaveRawMode() => _terminal.leaveRawMode();

  /// The next line, or null at end of input.
  String? readLine(String prompt) {
    // Go raw before showing the prompt, so nothing typed straight away gets echoed by
    // the terminal behind our back.
    _terminal.enterRawMode();
    try {
      _write(prompt);
      return _edit(prompt);
    } finally {
      _terminal.leaveRawMode();
    }
  }

  String? _edit(String prompt) {
    _prompt = prompt;
    _line = '';
    _cursor = 0;
    final entries = shell.history.entries;
    var position = entries.length;
    var unfinished = '';
    var previousWasTab = false;

    while (true) {
      final key = _readByte();
      switch (key) {
        case -1:
          return _line.isEmpty ? null : _line;
        case _newline || _return:
          _write('\n');
          return _line;
        case _tab:
          _complete(previousWasTab);
        case _backspace || _delete:
          _deleteBeforeCursor();
        case _escape:
          if (_readByte() != 0x5B) break; // '['
          switch (String.fromCharCode(_readByte().clamp(0, 0x10FFFF))) {
            case 'A' when position > 0:
              if (position == entries.length) unfinished = _line;
              position--;
              _replaceLine(entries[position]);
            case 'B' when position < entries.length:
              position++;
              _replaceLine(position == entries.length ? unfinished : entries[position]);
            case 'C':
              _moveCursor(_cursor < _line.length ? _cursor + 1 : _cursor);
            case 'D':
              _moveCursor(_cursor > 0 ? _cursor - 1 : 0);
            case 'H':
              _moveCursor(0);
            case 'F':
              _moveCursor(_line.length);
            case '3':
              _readByte(); // the ~ that ends the Delete key's sequence
              _deleteAtCursor();
          }
        case _ctrlA:
          _moveCursor(0);
        case _ctrlE:
          _moveCursor(_line.length);
        case _ctrlU:
          _line = _line.substring(_cursor);
          _cursor = 0;
          _redraw();
        case _ctrlC:
          _write('^C\n$prompt');
          _line = '';
          _cursor = 0;
          position = entries.length;
          unfinished = '';
        case _ctrlD:
          if (_line.isEmpty) {
            _write('\n');
            return null;
          }
          _deleteAtCursor();
        default:
          if (key >= 0x20) _insert(_readCharacter(key));
      }
      previousWasTab = key == _tab;
    }
  }

  /// Non-ASCII characters arrive as several bytes, and the first says how many follow.
  String _readCharacter(int first) {
    final extra = first >= 0xF0 ? 3 : first >= 0xE0 ? 2 : first >= 0xC0 ? 1 : 0;
    final bytes = [first];
    for (var i = 0; i < extra; i++) {
      final next = _readByte();
      if (next >= 0) bytes.add(next);
    }
    return utf8.decode(bytes, allowMalformed: true);
  }

  void _complete(bool secondTabInARow) {
    final completion = complete(shell, _line, _cursor);
    final replacement = completion.replacement;
    if (replacement != null) {
      _line = _line.substring(0, completion.wordStart) + replacement + _line.substring(_cursor);
      _cursor = completion.wordStart + replacement.length;
      _redraw();
    } else if (secondTabInARow && completion.choices.isNotEmpty) {
      _write('\n${completion.choices.join('  ')}\n');
      _redraw();
    } else {
      _write('\x07');
    }
  }

  void _insert(String text) {
    _line = _line.substring(0, _cursor) + text + _line.substring(_cursor);
    _cursor += text.length;
    final rest = _line.substring(_cursor);
    _write(text + rest + _left(rest.length));
  }

  void _deleteBeforeCursor() {
    if (_cursor == 0) return;
    _line = _line.substring(0, _cursor - 1) + _line.substring(_cursor);
    _cursor--;
    final rest = _line.substring(_cursor);
    _write('\b$rest ${_left(rest.length + 1)}');
  }

  void _deleteAtCursor() {
    if (_cursor == _line.length) return;
    _line = _line.substring(0, _cursor) + _line.substring(_cursor + 1);
    final rest = _line.substring(_cursor);
    _write('$rest ${_left(rest.length + 1)}');
  }

  void _moveCursor(int position) {
    if (position < _cursor) {
      _write(_left(_cursor - position));
    } else if (position > _cursor) {
      _write('\x1b[${position - _cursor}C');
    }
    _cursor = position;
  }

  void _replaceLine(String text) {
    _line = text;
    _cursor = text.length;
    _redraw();
  }

  void _redraw() => _write('\r\x1b[K$_prompt$_line${_left(_line.length - _cursor)}');
}
