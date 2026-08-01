import 'dart:io';

import 'editor.dart';
import 'output.dart';
import 'parser.dart';
import 'runner.dart';

const builtinNames = {'cd', 'complete', 'declare', 'echo', 'exit', 'history', 'jobs', 'pwd', 'type'};

/// Thrown by the exit builtin and caught by the main loop.
class ExitRequest implements Exception {
  final int status;

  ExitRequest(this.status);
}

List<String> _pathDirectories() =>
    (Platform.environment['PATH'] ?? '').split(Platform.isWindows ? ';' : ':').where((d) => d.isNotEmpty).toList();

bool isExecutableFile(String path) {
  final stat = FileStat.statSync(path);
  if (stat.type != FileSystemEntityType.file) return false;
  return Platform.isWindows || stat.mode & 0x49 != 0; // any of the 0111 execute bits
}

/// Full path of the first executable called [name] in PATH.
String? findExecutable(String name) {
  for (final dir in _pathDirectories()) {
    final candidate = '$dir/$name';
    if (isExecutableFile(candidate)) return candidate;
  }
  return null;
}

Iterable<String> executablesStartingWith(String prefix) sync* {
  for (final dir in _pathDirectories()) {
    List<FileSystemEntity> entries;
    try {
      entries = Directory(dir).listSync();
    } on FileSystemException {
      continue; // PATH often lists directories that don't exist
    }
    for (final entry in entries) {
      final name = entry.path.substring(entry.path.lastIndexOf('/') + 1);
      if (name.startsWith(prefix) && isExecutableFile(entry.path)) yield name;
    }
  }
}

/// Command history in memory, and syncing it with a file.
class History {
  final List<String> entries = [];
  int _saved = 0; // entries before this index are already on disk, so -a skips them

  /// The most recent entries, numbered from 1 over the whole history.
  String format(int limit) {
    final buffer = StringBuffer();
    final start = entries.length - limit < 0 ? 0 : entries.length - limit;
    for (var i = start; i < entries.length; i++) {
      buffer.write('${'${i + 1}'.padLeft(5)}  ${entries[i]}\n');
    }
    return buffer.toString();
  }

  void readFrom(String path) =>
      entries.addAll(File(path).readAsLinesSync().where((line) => line.trim().isNotEmpty));

  void writeTo(String path) {
    File(path).writeAsStringSync(entries.map((e) => '$e\n').join());
    _saved = entries.length;
  }

  void appendUnsavedTo(String path) {
    File(path).writeAsStringSync(entries.skip(_saved).map((e) => '$e\n').join(), mode: FileMode.append);
    _saved = entries.length;
  }

  void clear() {
    entries.clear();
    _saved = 0;
  }

  /// A missing HISTFILE just means starting with no history.
  void loadAtStartup(String path) {
    try {
      readFrom(path);
    } on FileSystemException {
      // normal on a first run; the file gets created on the way out
    }
    _saved = entries.length;
  }
}

class _Job {
  final int number;
  final Pipeline pipeline;
  final String command;

  _Job(this.number, this.pipeline, this.command);
}

/// The read-eval-print loop, plus the state that builtins are allowed to change.
class Shell {
  final History history = History();
  final Map<String, String?> variables = {}; // a null value means declared without a value
  final Map<String, String> completionScripts = {};
  final List<_Job> _jobs = [];
  String cwd = Directory.current.path;

  late final Runner _runner = Runner(this);
  late final LineEditor _editor = LineEditor(this);

  Future<int> run() async {
    final historyFile = Platform.environment['HISTFILE'];
    if (historyFile != null) history.loadAtStartup(resolve(historyFile));

    var status = 0;
    try {
      while (true) {
        await _noticeExits();
        reportJobs(terminalOut, includeRunning: false);
        final line = _editor.readLine(r'$ ');
        if (line == null) break;
        if (line.trim().isEmpty) continue;
        history.entries.add(line);
        await _execute(line);
      }
    } on ExitRequest catch (exit) {
      status = exit.status;
    }
    _editor.leaveRawMode();

    if (historyFile != null) {
      try {
        history.appendUnsavedTo(resolve(historyFile));
      } on FileSystemException {
        // on the way out there's nobody left to tell
      }
    }
    return status;
  }

  /// The line editor blocks the event loop, so this lets any process exits that arrived
  /// meanwhile be noticed before deciding which jobs are done.
  Future<void> _noticeExits() => Future<void>.delayed(const Duration(milliseconds: 5));

  Future<void> _execute(String line) async {
    await _noticeExits(); // `jobs` may have been typed while one finished
    final ParsedLine parsed;
    try {
      parsed = parseLine(line, variable);
    } on ShellSyntaxError catch (e) {
      terminalErr.write('$e\n');
      return;
    }
    if (parsed.commands.isEmpty) return;

    final pipeline = await _runner.start(parsed.commands, parsed.background);
    if (parsed.background) {
      var command = line.trim();
      command = command.substring(0, command.length - 1).trim();
      final number = _jobs.isEmpty ? 1 : _jobs.last.number + 1; // numbers free up as jobs finish
      _jobs.add(_Job(number, pipeline, command));
      terminalOut.write('[$number] ${pipeline.pid}\n');
    } else {
      await pipeline.wait();
    }
  }

  /// Shell variables win, then the environment.
  String? variable(String name) => variables[name] ?? Platform.environment[name];

  /// An absolute, lexically normalised path. Symlinks are left alone, so `pwd` shows the
  /// path the user went through.
  String resolve(String path) {
    final parts = <String>[];
    for (final part in (path.startsWith('/') ? path : '$cwd/$path').split('/')) {
      if (part.isEmpty || part == '.') continue;
      if (part == '..') {
        if (parts.isNotEmpty) parts.removeLast();
      } else {
        parts.add(part);
      }
    }
    return '/${parts.join('/')}';
  }

  /// Where running [name] would land: a PATH search, unless it contains a slash.
  String? locate(String name) {
    if (!name.contains('/')) return findExecutable(name);
    final path = resolve(name);
    return isExecutableFile(path) ? path : null;
  }

  /// Prints finished jobs, and running ones too for the jobs builtin, then forgets the finished.
  void reportJobs(Output out, {required bool includeRunning}) {
    final total = _jobs.length;
    final finished = <_Job>[];
    for (var i = 0; i < total; i++) {
      final job = _jobs[i];
      final marker = switch (total - 1 - i) { 0 => '+', 1 => '-', _ => ' ' };
      if (job.pipeline.isFinished) {
        out.write('[${job.number}]$marker  ${'Done'.padRight(24)}${job.command}\n');
        finished.add(job);
      } else if (includeRunning) {
        out.write('[${job.number}]$marker  ${'Running'.padRight(24)}${job.command} &\n');
      }
    }
    for (final job in finished) {
      job.pipeline.stopStragglers();
      _jobs.remove(job);
    }
  }

  void runBuiltin(List<String> argv, Output out, Output err) {
    final args = argv.sublist(1);
    switch (argv[0]) {
      case 'echo':
        out.write('${args.join(' ')}\n');
      case 'exit':
        throw ExitRequest(args.isEmpty ? 0 : int.tryParse(args[0]) ?? 2);
      case 'pwd':
        out.write('$cwd\n');
      case 'cd':
        _cd(args, err);
      case 'type':
        for (final name in args) {
          final location = builtinNames.contains(name) ? null : locate(name);
          if (builtinNames.contains(name)) {
            out.write('$name is a shell builtin\n');
          } else if (location != null) {
            out.write('$name is $location\n');
          } else {
            err.write('$name: not found\n');
          }
        }
      case 'history':
        _history(args, out, err);
      case 'jobs':
        reportJobs(out, includeRunning: true);
      case 'complete':
        _complete(args, out, err);
      case 'declare':
        _declare(args, out, err);
    }
  }

  void _cd(List<String> args, Output err) {
    final target = args.isNotEmpty ? args[0] : variable('HOME');
    if (target == null) {
      err.write('cd: HOME not set\n');
      return;
    }
    final directory = resolve(target);
    switch (FileSystemEntity.typeSync(directory)) {
      case FileSystemEntityType.directory:
        cwd = directory;
        Directory.current = directory;
      case FileSystemEntityType.notFound:
        err.write('cd: $target: No such file or directory\n');
      default:
        err.write('cd: $target: Not a directory\n');
    }
  }

  void _history(List<String> args, Output out, Output err) {
    if (args.isEmpty) {
      out.write(history.format(history.entries.length));
      return;
    }
    final option = args[0];
    if (option == '-r' || option == '-w' || option == '-a') {
      final file = args.length > 1 ? args[1] : Platform.environment['HISTFILE'];
      if (file == null) {
        err.write('history: $option: needs a file name\n');
        return;
      }
      final path = resolve(file);
      try {
        switch (option) {
          case '-r':
            history.readFrom(path);
          case '-w':
            history.writeTo(path);
          default:
            history.appendUnsavedTo(path);
        }
      } on FileSystemException catch (e) {
        final missing = e.osError?.errorCode == 2 || !File(path).parent.existsSync() || (option == '-r' && !File(path).existsSync());
        err.write('history: $file: ${missing ? 'No such file or directory' : e.message}\n');
      }
    } else if (option == '-c') {
      history.clear();
    } else if (RegExp(r'^\d+$').hasMatch(option)) {
      out.write(history.format(int.parse(option)));
    } else {
      err.write('history: $option: numeric argument required\n');
    }
  }

  void _complete(List<String> args, Output out, Output err) {
    final option = args.isEmpty ? '-p' : args[0];
    final names = args.skip(1).toList();
    switch (option) {
      case '-C':
        if (names.length < 2) {
          err.write('complete: usage: complete -C script name [name ...]\n');
          return;
        }
        for (final name in names.skip(1)) {
          completionScripts[name] = names[0];
        }
      case '-r':
        if (names.isEmpty) completionScripts.clear();
        names.forEach(completionScripts.remove);
      case '-p':
        for (final name in names.isEmpty ? (completionScripts.keys.toList()..sort()) : names) {
          final script = completionScripts[name];
          if (script != null) {
            out.write("complete -C '$script' $name\n");
          } else {
            err.write('complete: $name: no completion specification\n');
          }
        }
      default:
        err.write('complete: $option: invalid option\n');
    }
  }

  void _declare(List<String> args, Output out, Output err) {
    if (args.isEmpty || (args.length == 1 && args[0] == '-p')) {
      for (final name in variables.keys.toList()..sort()) {
        _describe(name, out, err);
      }
    } else if (args[0] == '-p') {
      for (final name in args.skip(1)) {
        _describe(name, out, err);
      }
    } else {
      for (final assignment in args) {
        final equals = assignment.indexOf('=');
        final name = equals < 0 ? assignment : assignment.substring(0, equals);
        if (!isValidName(name)) {
          err.write("declare: `$assignment': not a valid identifier\n");
        } else if (equals >= 0) {
          variables[name] = assignment.substring(equals + 1);
        } else {
          variables.putIfAbsent(name, () => null); // declared, but with no value yet
        }
      }
    }
  }

  void _describe(String name, Output out, Output err) {
    String escape(String value) => value.replaceAllMapped(RegExp(r'[\\"$`]'), (m) => '\\${m[0]}');
    final env = Platform.environment[name];
    if (variables.containsKey(name)) {
      final value = variables[name];
      out.write('declare -- $name${value == null ? '' : '="${escape(value)}"'}\n');
    } else if (env != null) {
      out.write('declare -x $name="${escape(env)}"\n');
    } else {
      err.write('declare: $name: not found\n');
    }
  }
}
