import 'dart:convert';
import 'dart:io';

import 'config.dart';
import 'resp.dart';
import 'resp_parser.dart';

/// The append-only file: every write, in the same format clients send it, so it
/// can be replayed after a restart. A manifest next to it says which file is the
/// one currently being written to.
class Aof {
  Aof._(this._file, this._syncEveryWrite);

  final RandomAccessFile _file;
  final bool _syncEveryWrite;

  /// Sets up the directory, manifest and file if they're missing, and replays whatever is already there.
  static Aof open(Config config, void Function(List<String> command) replay) {
    final directory = joinPath(config.get('dir')!, config.get('appenddirname')!);
    final baseName = config.get('appendfilename')!;
    final manifest = File(joinPath(directory, '$baseName.manifest'));

    String fileName;
    if (manifest.existsSync()) {
      fileName = _incrementalFileIn(manifest, baseName);
    } else {
      Directory(directory).createSync(recursive: true);
      fileName = '$baseName.1.incr.aof';
      File(joinPath(directory, fileName)).writeAsBytesSync(const <int>[]);
      manifest.writeAsStringSync('file $fileName seq 1 type i\n');
    }

    final file = File(joinPath(directory, fileName));
    if (file.existsSync()) {
      _replayFrom(file, replay);
    }
    final handle = file.openSync(mode: FileMode.append);
    return Aof._(handle, (config.get('appendfsync') ?? '').toLowerCase() == 'always');
  }

  void append(List<String> command) {
    _file.writeFromSync(Resp.bulkArray(command));
    if (_syncEveryWrite) {
      // "always" means it must be on disk before the client hears back.
      _file.flushSync();
    }
  }

  /// Manifest lines look like: file appendonly.aof.1.incr.aof seq 1 type i
  static String _incrementalFileIn(File manifest, String baseName) {
    String? found;
    for (final line in manifest.readAsLinesSync(encoding: latin1)) {
      final words = line.trim().split(RegExp(r'\s+'));
      String? name;
      String? type;
      for (var i = 0; i + 1 < words.length; i += 2) {
        if (words[i] == 'file') {
          name = words[i + 1];
        } else if (words[i] == 'type') {
          type = words[i + 1];
        }
      }
      if (type == 'i' && name != null) {
        found = name; // if there are several, the last one is the newest
      }
    }
    return found ?? '$baseName.1.incr.aof';
  }

  static void _replayFrom(File file, void Function(List<String> command) replay) {
    final parser = RespParser()..add(file.readAsBytesSync());
    try {
      while (true) {
        final parsed = parser.next();
        if (parsed == null) {
          // Nothing left, or a crash left half a command at the end. Everything before it still counts.
          break;
        }
        if (parsed.args.isNotEmpty) {
          replay(parsed.args);
        }
      }
    } on ProtocolError catch (e) {
      stderr.writeln('Stopped replaying the append-only file: $e');
    }
  }
}
