import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

/// Where a builtin's text goes.
abstract interface class Output {
  void write(String text);
}

/// Synchronous writes to a file or descriptor. Dart's own `stdout` is asynchronous, and
/// the line editor blocks the event loop while it waits for keys, so a prompt written
/// through it might never show up.
class FileOutput implements Output {
  final RandomAccessFile? _file;
  final int _fd;

  FileOutput(RandomAccessFile this._file) : _fd = -1;

  /// Writes straight to one of our own descriptors. Reopening /dev/stdout instead would
  /// give us a second file offset, and when stdout is a file the programs that inherit
  /// it would then overwrite what we wrote.
  FileOutput._descriptor(this._fd) : _file = null;

  factory FileOutput.append(String path) => FileOutput(File(path).openSync(mode: FileMode.append));

  @override
  void write(String text) => writeBytes(utf8.encode(text));

  void writeBytes(List<int> bytes) {
    final file = _file;
    if (file == null) {
      _writeDescriptor(_fd, bytes);
      return;
    }
    try {
      // Dart's append mode only starts at the end. Moving there before every write
      // makes several writers to one file (`> f 2> f`) append like O_APPEND does.
      try {
        file.setPositionSync(file.lengthSync());
      } on FileSystemException {
        // not a regular file
      }
      file.writeFromSync(bytes);
    } on FileSystemException {
      // whoever was reading has gone away
    }
  }

  void close() => _file?.closeSync();
}

/// Collects text, for a builtin whose output feeds the next command.
class BufferOutput implements Output {
  final StringBuffer buffer = StringBuffer();

  @override
  void write(String text) => buffer.write(text);
}

final FileOutput terminalOut = FileOutput._descriptor(1);
final FileOutput terminalErr = FileOutput._descriptor(2);

// dart:io has no synchronous write to an existing descriptor, so this uses libc's.
final DynamicLibrary _libc = DynamicLibrary.process();
final int Function(int, Pointer<Uint8>, int) _write =
    _libc.lookupFunction<IntPtr Function(Int32, Pointer<Uint8>, IntPtr), int Function(int, Pointer<Uint8>, int)>('write');
final Pointer<Uint8> Function(int) _malloc =
    _libc.lookupFunction<Pointer<Uint8> Function(IntPtr), Pointer<Uint8> Function(int)>('malloc');
final void Function(Pointer<Uint8>) _free =
    _libc.lookupFunction<Void Function(Pointer<Uint8>), void Function(Pointer<Uint8>)>('free');

void _writeDescriptor(int fd, List<int> bytes) {
  if (bytes.isEmpty) return;
  final buffer = _malloc(bytes.length);
  try {
    buffer.asTypedList(bytes.length).setAll(0, bytes);
    var done = 0;
    while (done < bytes.length) {
      final written = _write(fd, buffer + done, bytes.length - done);
      if (written <= 0) break; // whoever was reading has gone away
      done += written;
    }
  } finally {
    _free(buffer);
  }
}
