import 'dart:collection';
import 'dart:io';

import 'errors.dart';
import 'peer_connection.dart';
import 'torrent.dart';
import 'tracker.dart';

/// Downloads pieces from several peers at once. Pieces sit in a shared queue
/// and each peer gets its own async worker that takes the next one. If a peer
/// fails, its piece goes back in the queue for another peer, and that peer is dropped.
///
/// Everything runs on one isolate, so the queue and the counter need no locks:
/// workers only interleave at awaits.
class Downloader {
  static const _maxPeers = 5;

  final Torrent torrent;
  final List<PeerAddress> peers;
  final bool withExtensions;

  int _remaining = 0;

  Downloader(this.torrent, this.peers, this.withExtensions);

  Future<void> downloadPiece(int index, String output) =>
      _download([index], output, 0);

  Future<void> downloadAll(String output) => _download(
      [for (var i = 0; i < torrent.pieceHashes.length; i++) i], output, -1);

  /// Writes each piece to the file as soon as it arrives. offsetOverride 0 puts
  /// everything at the start, for single-piece downloads. -1 puts each piece at
  /// its real place in the file.
  Future<void> _download(List<int> pieces, String output, int offsetOverride) async {
    if (peers.isEmpty) {
      throw const BitTorrentException("the tracker didn't give us any peers");
    }

    final queue = ListQueue<int>.of(pieces);
    _remaining = pieces.length;
    final file = File(output).openSync(mode: FileMode.write); // creates or truncates
    try {
      await Future.wait([
        for (final peer in peers.take(_maxPeers))
          _work(peer, queue, file, offsetOverride),
      ]);
    } finally {
      file.closeSync();
    }

    if (_remaining > 0) {
      throw BitTorrentException(
          'every peer failed with $_remaining piece(s) still missing');
    }
  }

  Future<void> _work(PeerAddress peer, ListQueue<int> queue, RandomAccessFile file,
      int offsetOverride) async {
    PeerConnection? opened;
    try {
      final connection =
          opened = await PeerConnection.open(peer, torrent.infoHash, withExtensions);
      while (_remaining > 0) {
        // Nothing to take right now, but another worker may fail and hand a piece back.
        if (queue.isEmpty) {
          await Future<void>.delayed(const Duration(milliseconds: 200));
          continue;
        }
        final index = queue.removeFirst();
        try {
          final piece = await connection.downloadPiece(
              index, torrent.sizeOfPiece(index), torrent.pieceHashes[index]);
          final offset = offsetOverride >= 0 ? offsetOverride : index * torrent.pieceLength;
          // Synchronous, so no other worker can move the file position between these two calls.
          file.setPositionSync(offset);
          file.writeFromSync(piece);
          _remaining--;
        } catch (_) {
          queue.addFirst(index); // someone else can have a go
          rethrow;
        }
      }
    } catch (e) {
      stderr.writeln('Giving up on peer $peer: ${errorMessage(e)}');
    } finally {
      opened?.close();
    }
  }
}
