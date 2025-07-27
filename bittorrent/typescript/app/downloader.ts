import { open } from "node:fs/promises";
import type { FileHandle } from "node:fs/promises";
import { PeerConnection } from "./peer.ts";
import type { Torrent } from "./torrent.ts";
import { describePeer } from "./tracker.ts";
import type { Peer } from "./tracker.ts";

const MAX_PEERS = 5;
const IDLE_POLL_MS = 200;

// Shared by every peer's worker.
interface Job {
  queue: number[];
  remaining: number;
  file: FileHandle;
  offsetOverride: number;
}

/**
 * Pulls pieces from several peers at once off a shared queue, one async worker
 * per peer. A failing peer puts its piece back and gets dropped.
 */
export class Downloader {
  private readonly torrent: Torrent;
  private readonly peers: Peer[];
  private readonly withExtensions: boolean;

  constructor(torrent: Torrent, peers: Peer[], withExtensions: boolean) {
    this.torrent = torrent;
    this.peers = peers;
    this.withExtensions = withExtensions;
  }

  async downloadPiece(index: number, output: string): Promise<void> {
    if (!Number.isInteger(index) || index < 0 || index >= this.torrent.pieceHashes.length) {
      throw new Error(`no piece ${index}: the torrent has ${this.torrent.pieceHashes.length}`);
    }
    await this.download([index], output, 0);
  }

  async downloadAll(output: string): Promise<void> {
    await this.download(
      this.torrent.pieceHashes.map((_, index) => index),
      output,
      -1,
    );
  }

  // offsetOverride 0 writes at the start (single-piece downloads); -1 writes
  // each piece at its real offset.
  private async download(pieces: number[], output: string, offsetOverride: number): Promise<void> {
    if (this.peers.length === 0) {
      throw new Error("the tracker didn't give us any peers");
    }

    const file = await open(output, "w");
    const job: Job = { queue: [...pieces], remaining: pieces.length, file, offsetOverride };
    try {
      await Promise.all(this.peers.slice(0, MAX_PEERS).map((peer) => this.work(peer, job)));
    } finally {
      await file.close();
    }

    if (job.remaining > 0) {
      throw new Error(`every peer failed with ${job.remaining} piece(s) still missing`);
    }
  }

  private async work(peer: Peer, job: Job): Promise<void> {
    let connection: PeerConnection | null = null;
    try {
      connection = await PeerConnection.open(peer, this.torrent.infoHash, this.withExtensions);
      while (job.remaining > 0) {
        const index = job.queue.shift();
        if (index === undefined) {
          // Others are still working on the last pieces. One may fail and put its piece back.
          await new Promise((resolve) => setTimeout(resolve, IDLE_POLL_MS));
          continue;
        }
        try {
          const piece = await connection.downloadPiece(
            index,
            this.torrent.sizeOfPiece(index),
            this.torrent.pieceHashes[index] as Buffer,
          );
          const offset = job.offsetOverride >= 0 ? job.offsetOverride : index * this.torrent.pieceLength;
          await job.file.write(piece, 0, piece.length, offset); // positional writes don't disturb each other
          job.remaining--;
        } catch (error) {
          job.queue.unshift(index);
          throw error;
        }
      }
    } catch (error) {
      console.error(`Giving up on peer ${describePeer(peer)}: ${errorMessage(error)}`);
    } finally {
      connection?.close();
    }
  }
}

export function errorMessage(error: unknown): string {
  return error instanceof Error ? error.message : String(error);
}
