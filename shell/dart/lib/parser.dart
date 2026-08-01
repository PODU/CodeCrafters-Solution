/// Turns a line into commands: quotes, escapes, `$VAR` expansion and the `|`, `&` and `>`
/// operators, in one pass. Expansion happens here because word splitting depends on the
/// quotes around a value.
library;

class Redirection {
  /// 1 for stdout, 2 for stderr.
  final int fd;
  final String target;
  final bool append;

  Redirection(this.fd, this.target, this.append);
}

class Command {
  final List<String> argv = [];
  final List<Redirection> redirections = [];
}

/// A whole input line: one command, or several joined by pipes, maybe ending in `&`.
class ParsedLine {
  final List<Command> commands;
  final bool background;

  ParsedLine(this.commands, this.background);
}

class ShellSyntaxError implements Exception {
  final String token;

  ShellSyntaxError(this.token);

  @override
  String toString() => "syntax error near unexpected token `$token'";
}

final _validName = RegExp(r'^[A-Za-z_][A-Za-z0-9_]*$');
final _nameChar = RegExp(r'[A-Za-z0-9_]');
final _space = RegExp(r'\s');

bool isValidName(String name) => _validName.hasMatch(name);

ParsedLine parseLine(String line, String? Function(String) lookup) => _Parser(line, lookup).run();

class _Parser {
  final String input;
  final String? Function(String) lookup;
  int pos = 0;
  final StringBuffer word = StringBuffer();
  bool inWord = false;
  bool plain = true; // the current word has no quotes, escapes or expansions
  final List<Command> commands = [];
  Command current = Command();
  bool hasContent = false;
  bool expectingTarget = false;
  int targetFd = 1;
  bool targetAppend = false;
  bool background = false;

  _Parser(this.input, this.lookup);

  String? at(int index) => index < input.length ? input[index] : null;

  bool isSpace(String? c) => c != null && _space.hasMatch(c);

  ParsedLine run() {
    while (pos < input.length) {
      final c = input[pos];
      switch (c) {
        case "'":
          singleQuoted();
        case '"':
          doubleQuoted();
        case r'\':
          escape();
        case r'$':
          expansion(false);
        case '|':
          pipe();
        case '&':
          ampersand();
        case '>':
          redirection();
        case '~':
          tilde();
        default:
          if (isSpace(c)) {
            endWord();
          } else {
            startWord();
            word.write(c);
          }
          pos++;
      }
    }

    endWord();
    if (expectingTarget) throw ShellSyntaxError('newline');
    if (hasContent) {
      endCommand();
    } else if (commands.isNotEmpty) {
      throw ShellSyntaxError('newline'); // the line ended right after a |
    }
    return ParsedLine(commands, background);
  }

  void singleQuoted() {
    startQuotedWord();
    final close = input.indexOf("'", pos + 1);
    final end = close < 0 ? input.length : close;
    word.write(input.substring(pos + 1, end));
    pos = end + 1;
  }

  void doubleQuoted() {
    startQuotedWord();
    pos++;
    while (pos < input.length && input[pos] != '"') {
      final c = input[pos];
      final next = at(pos + 1);
      if (c == r'\' && next != null && '"\\\$`\n'.contains(next)) {
        word.write(next);
        pos += 2;
      } else if (c == r'$') {
        expansion(true);
      } else {
        word.write(c);
        pos++;
      }
    }
    pos++;
  }

  void escape() {
    startQuotedWord();
    final next = at(pos + 1);
    if (next != null) word.write(next);
    pos += 2;
  }

  /// `$NAME` and `${NAME}`. Anything else starting with `$` is just a dollar sign.
  void expansion(bool quoted) {
    int start, end, next;
    if (at(pos + 1) == '{') {
      start = pos + 2;
      end = input.indexOf('}', start);
      next = end + 1;
    } else {
      start = end = pos + 1;
      while (end < input.length && _nameChar.hasMatch(input[end])) {
        end++;
      }
      next = end;
    }

    if (end < 0 || !isValidName(input.substring(start, end))) {
      if (!quoted) startWord();
      word.write(r'$');
      pos++;
      return;
    }

    final value = lookup(input.substring(start, end));
    pos = next;
    plain = false;
    hasContent = true;
    if (value == null) return; // an unset name adds nothing, not even an empty word
    if (quoted) {
      word.write(value);
      return;
    }
    for (final c in value.split('')) {
      // unquoted values are split into words
      if (isSpace(c)) {
        endWord();
      } else {
        startWord();
        word.write(c);
      }
    }
    plain = false;
  }

  void pipe() {
    endWord();
    if (expectingTarget || !hasContent) throw ShellSyntaxError('|');
    endCommand();
    pos++;
  }

  void ampersand() {
    endWord();
    // There's no && or mid-line &, so the only legal place is the very end.
    if (expectingTarget || !hasContent || input.substring(pos + 1).trim().isNotEmpty) {
      throw ShellSyntaxError('&');
    }
    background = true;
    pos = input.length;
  }

  void redirection() {
    var fd = 1;
    // The 2 in `cmd 2> file` arrives as an ordinary word, so claim it here.
    // `cmd "2"> file` and `cmd a2> file` stay as normal arguments.
    final text = word.toString();
    if (inWord && plain && (text == '1' || text == '2')) {
      fd = int.parse(text);
      word.clear();
      inWord = false;
    }
    endWord();
    if (expectingTarget) throw ShellSyntaxError('>');
    final append = at(pos + 1) == '>';
    pos += append ? 2 : 1;
    expectingTarget = true;
    targetFd = fd;
    targetAppend = append;
    hasContent = true;
  }

  void tilde() {
    final next = at(pos + 1);
    final standsAlone = next == null || next == '/' || isSpace(next);
    final home = lookup('HOME');
    if (!inWord && standsAlone && home != null) {
      startQuotedWord();
      word.write(home);
    } else {
      startWord();
      word.write('~');
    }
    pos++;
  }

  void startWord() {
    if (!inWord) {
      inWord = true;
      plain = true;
    }
    hasContent = true;
  }

  void startQuotedWord() {
    startWord();
    plain = false;
  }

  void endWord() {
    if (!inWord) return;
    if (expectingTarget) {
      current.redirections.add(Redirection(targetFd, word.toString(), targetAppend));
      expectingTarget = false;
    } else {
      current.argv.add(word.toString());
    }
    word.clear();
    inWord = false;
  }

  void endCommand() {
    commands.add(current);
    current = Command();
    hasContent = false;
  }
}
