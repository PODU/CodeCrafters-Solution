import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

/// Pull-style, buffered reading over a socket's byte stream, which dart:io
/// only offers push-style. Every wait for more data is bounded by [timeout],
/// so a client that goes quiet can't hold its connection open forever.
class ByteReader {
  ByteReader(Stream<Uint8List> stream, this.timeout) : _chunks = StreamIterator(stream);

  final StreamIterator<Uint8List> _chunks;
  final Duration timeout;
  Uint8List _buffer = Uint8List(0);
  int _offset = 0;

  /// Returns the buffered bytes up to and including the next '\n', or all of
  /// them if there's no '\n' yet. Waits for more data first if nothing is
  /// buffered. Returns null at the end of the stream.
  Future<Uint8List?> readToNewline() async {
    if (!await _fill()) {
      return null;
    }
    final newline = _buffer.indexOf(0x0A, _offset);
    return _take(newline < 0 ? _buffer.length : newline + 1);
  }

  /// Reads [count] bytes, or fewer if the stream ends first.
  Future<Uint8List> read(int count) async {
    final out = BytesBuilder(copy: false);
    while (out.length < count && await _fill()) {
      out.add(_take(min(_buffer.length, _offset + count - out.length)));
    }
    return out.takeBytes();
  }

  Future<void> cancel() => _chunks.cancel();

  /// Makes sure at least one unread byte is buffered. Returns false at the end of the stream.
  /// Throws a [TimeoutException] if nothing arrives within [timeout].
  Future<bool> _fill() async {
    while (_offset >= _buffer.length) {
      if (!await _chunks.moveNext().timeout(timeout)) {
        return false;
      }
      _buffer = _chunks.current;
      _offset = 0;
    }
    return true;
  }

  Uint8List _take(int end) {
    final piece = Uint8List.sublistView(_buffer, _offset, end);
    _offset = end;
    return piece;
  }
}
