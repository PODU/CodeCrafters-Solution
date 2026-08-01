import 'dart:async';
import 'dart:io';
import 'dart:io' as io show pid;

import 'output.dart';
import 'parser.dart';
import 'shell.dart';

/// A started program and whether it has exited yet.
class _Program {
  final Process process;
  bool done = false;
  late final Future<void> exited;

  /// Settles once everything it wrote has been passed on.
  final List<Future<void>> forwarding = [];

  _Program(this.process) {
    exited = process.exitCode.then((_) => done = true);
  }
}

/// Everything started for one line. Its fate is decided by the last command.
class Pipeline {
  static const _stragglerGrace = Duration(milliseconds: 200);

  final List<_Program> _programs;
  final _Program? _last;

  Pipeline._(this._programs, this._last);

  bool get isFinished => _last == null || _last.done;

  Future<void> wait() async {
    final last = _last;
    if (last != null) {
      await last.exited;
      await Future.wait(last.forwarding).timeout(const Duration(seconds: 1), onTimeout: () => []);
    }
    // `tail -f f | head -n 5` would hang if we waited for tail, which only notices that
    // head is gone on its next write. So the rest get a moment, then they're stopped.
    await Future.any([Future.wait(_programs.map((p) => p.exited)), Future<void>.delayed(_stragglerGrace)]);
    stopStragglers();
  }

  void stopStragglers() {
    for (final program in _programs) {
      if (!program.done) program.process.kill(ProcessSignal.sigterm);
    }
  }

  /// `[1] 1234` shows the last program, or the shell itself for an all-builtin job.
  int get pid => (_last ?? (_programs.isEmpty ? null : _programs.last))?.process.pid ?? io.pid;
}

/// Where a command's output goes. Null means "wherever the pipeline sends it".
class _Targets {
  String? stdout;
  String? stderr;
}

/// Starts programs and builtins and connects them by passing data along.
class Runner {
  // In a pipeline each part is really a subshell, so these can't affect the shell.
  static const _onlyMeaningfulInTheShell = {'cd', 'exit'};

  final Shell shell;

  Runner(this.shell);

  Future<Pipeline> start(List<Command> commands, bool background) async {
    final count = commands.length;
    final targets = commands.map(_openRedirections).toList();
    final programs = List<_Program?>.filled(count, null);

    // Start the programs first, so that everything has a stdin to write to below.
    for (var i = 0; i < count; i++) {
      final command = commands[i];
      final target = targets[i];
      if (target == null || command.argv.isEmpty || builtinNames.contains(command.argv[0])) continue;
      if (shell.locate(command.argv[0]) == null) continue;
      // A lone program with nothing to redirect simply shares our terminal.
      final simple = count == 1 && target.stdout == null && target.stderr == null;
      try {
        // The executable is the name as typed: it's found on PATH and becomes argv[0].
        final process = await Process.start(command.argv[0], command.argv.sublist(1),
            workingDirectory: shell.cwd, mode: simple ? ProcessStartMode.inheritStdio : ProcessStartMode.normal);
        programs[i] = _Program(process);
      } on ProcessException catch (e) {
        terminalErr.write('${command.argv[0]}: ${e.message}\n');
      }
    }

    for (var i = 0; i < count; i++) {
      final program = programs[i];
      if (program == null) continue;
      final process = program.process;
      final target = targets[i]!;
      final next = i + 1 < count ? programs[i + 1] : null;
      final simple = count == 1 && target.stdout == null && target.stderr == null;
      if (simple) continue;
      unawaited(process.stdin.done.catchError((_) {})); // it may exit before reading it all

      // Our stdin can't be handed over, so the first command reads nothing, and so does
      // anything after a command whose output went to a file.
      if (i == 0 || (programs[i - 1] != null && targets[i - 1]?.stdout != null)) {
        unawaited(process.stdin.close());
      }

      if (target.stdout != null) {
        program.forwarding.add(_forward(process.stdout, FileOutput.append(target.stdout!)));
      } else if (next != null) {
        program.forwarding.add(_pipe(process.stdout, next.process.stdin));
      } else if (i < count - 1) {
        // Builtins never read stdin, so this is thrown away. Dropping the pipe instead
        // would make `ls | type exit` complain: the Dart VM's children ignore SIGPIPE, so
        // they get EPIPE. Endless writers are stopped once the pipeline is done.
        unawaited(process.stdout.drain<void>());
      } else {
        program.forwarding.add(_forward(process.stdout, terminalOut, close: false));
      }
      program.forwarding.add(
          _forward(process.stderr, target.stderr != null ? FileOutput.append(target.stderr!) : terminalErr, close: target.stderr != null));
    }

    // Then the builtins (and unknown commands), which run to completion right away.
    final inline = count == 1 && !background;
    for (var i = 0; i < count; i++) {
      if (programs[i] != null) continue;
      final next = i + 1 < count ? programs[i + 1] : null;
      final buffer = i < count - 1 ? BufferOutput() : null;
      _runInternally(commands[i], targets[i], buffer, inSubshell: !inline);
      if (next != null) {
        next.process.stdin.write(buffer!.buffer.toString());
        unawaited(next.process.stdin.close().catchError((_) {}));
      }
    }

    final started = programs.whereType<_Program>().toList();
    return Pipeline._(started, programs[count - 1]);
  }

  Future<void> _forward(Stream<List<int>> from, FileOutput to, {bool close = true}) async {
    await for (final chunk in from) {
      to.writeBytes(chunk);
    }
    if (close) to.close();
  }

  /// Moves bytes along as they arrive. `tail -f | head` can't wait for a full buffer.
  Future<void> _pipe(Stream<List<int>> from, IOSink to) async {
    try {
      await for (final chunk in from) {
        to.add(chunk);
        await to.flush();
      }
    } on Object {
      // the reader has gone away
    }
    await to.close().catchError((_) {});
  }

  /// Creates or truncates every target up front, like a shell does before running
  /// anything. After that every writer appends, so `cmd > f 2> f` doesn't overwrite
  /// itself. Null, after complaining, if a target can't be opened.
  _Targets? _openRedirections(Command command) {
    final targets = _Targets();
    for (final redirection in command.redirections) {
      final path = shell.resolve(redirection.target);
      try {
        File(path).openSync(mode: redirection.append ? FileMode.append : FileMode.write).closeSync();
      } on FileSystemException {
        final reason = FileSystemEntity.isDirectorySync(path)
            ? 'Is a directory'
            : Directory(File(path).parent.path).existsSync()
                ? 'Permission denied'
                : 'No such file or directory';
        terminalErr.write('${redirection.target}: $reason\n');
        return null;
      }
      if (redirection.fd == 2) {
        targets.stderr = path;
      } else {
        targets.stdout = path;
      }
    }
    return targets;
  }

  /// Runs a builtin, or reports an unknown command, which obeys 2> just the same.
  void _runInternally(Command command, _Targets? targets, BufferOutput? buffer, {required bool inSubshell}) {
    if (targets == null || command.argv.isEmpty) return;
    final opened = <FileOutput>[];
    FileOutput open(String path) {
      final file = FileOutput.append(path);
      opened.add(file);
      return file;
    }

    final Output out = targets.stdout != null ? open(targets.stdout!) : (buffer ?? terminalOut);
    final Output err = targets.stderr != null ? open(targets.stderr!) : terminalErr;
    try {
      final name = command.argv[0];
      if (!builtinNames.contains(name)) {
        err.write('$name: command not found\n');
      } else if (!(inSubshell && _onlyMeaningfulInTheShell.contains(name))) {
        shell.runBuiltin(command.argv, out, err);
      }
    } finally {
      for (final file in opened) {
        file.close();
      }
    }
  }
}
