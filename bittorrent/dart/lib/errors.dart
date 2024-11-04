import 'dart:io';

/// Something went wrong talking to a tracker or a peer. It counts as an
/// [IOException], so it gets caught alongside socket and HTTP failures.
class BitTorrentException implements IOException {
  final String message;

  const BitTorrentException(this.message);

  @override
  String toString() => message;
}

/// The message to show a person, without Dart's "SomethingException:" prefixes.
String errorMessage(Object error) {
  if (error is BitTorrentException) return error.message;
  if (error is SocketException) {
    final os = error.osError?.message ?? '';
    return os.isEmpty ? error.message : '${error.message}: $os';
  }
  if (error is FileSystemException) {
    final os = error.osError?.message ?? '';
    final path = error.path == null ? '' : ' (${error.path})';
    return '${error.message}${os.isEmpty ? '' : ': $os'}$path';
  }
  if (error is HttpException) return error.message;
  if (error is FormatException) return error.message;
  return error.toString();
}
