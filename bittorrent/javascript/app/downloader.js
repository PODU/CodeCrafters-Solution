import { open } from "node:fs/promises";
import { setTimeout as sleep } from "node:timers/promises";
import { PeerConnection } from "./peer_connection.js";
import { describe } from "./tracker.js";

const MAX_PEERS = 5;
const POLL_MS = 200;

/**
 * Downloads pieces from several peers at once. Pieces sit in a shared queue
 * and each peer gets its own async worker that takes the next one. If a peer
 * fails, its piece goes back in the queue for another peer, and that peer is dropped.
 */
export class Downloader {
  constructor(torrent, peers, withExtensions) {
    this.torrent = torrent;
    this.peers = peers;
    this.withExtensions = withExtensions;
  }

  async downloadPiece(index, output) {
    if (!Number.isInteger(index) || index < 0 || index >= this.torrent.pieceHashes.length) {
      throw new Error(`no piece ${index}; the torrent has ${this.torrent.pieceHashes.length}`);
    }
    await this.download([index], output, 0);
  }

  async downloadAll(output) {
    await this.download(this.torrent.pieceHashes.map((_, i) => i), output, -1);
  }

  /**
   * Writes each piece to the file as soon as it arrives. offsetOverride 0 puts
   * everything at the start, for single-piece downloads. -1 puts each piece at
   * its real place in the file.
   */
  async download(pieces, output, offsetOverride) {
    if (this.peers.length === 0) {
      throw new Error("the tracker didn't give us any peers");
    }

    const state = { queue: [...pieces], remaining: pieces.length };
    const file = await open(output, "w");
    try {
      await Promise.all(
        this.peers.slice(0, MAX_PEERS).map((peer) => this.work(peer, state, file, offsetOverride)),
      );
    } finally {
      await file.close();
    }

    if (state.remaining > 0) {
      throw new Error(`every peer failed with ${state.remaining} piece(s) still missing`);
    }
  }

  /** One peer's worker. It never rejects: a failing peer is reported and dropped. */
  async work(peer, state, file, offsetOverride) {
    let connection = null;
    try {
      connection = await PeerConnection.open(peer, this.torrent.infoHash, this.withExtensions);
      while (state.remaining > 0) {
        // Wait rather than stop when the queue is empty: another worker's piece may come back.
        const index = state.queue.shift();
        if (index === undefined) {
          await sleep(POLL_MS);
          continue;
        }
        try {
          const piece = await connection.downloadPiece(
            index,
            this.torrent.sizeOfPiece(index),
            this.torrent.pieceHashes[index],
          );
          const offset = offsetOverride >= 0 ? offsetOverride : index * this.torrent.pieceLength;
          await file.write(piece, 0, piece.length, offset); // positional writes don't get in each other's way
          state.remaining--;
        } catch (error) {
          state.queue.unshift(index); // someone else can have a go
          throw error;
        }
      }
    } catch (error) {
      process.stderr.write(`Giving up on peer ${describe(peer)}: ${error.message}\n`);
    } finally {
      connection?.close();
    }
  }
}
