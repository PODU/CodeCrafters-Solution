import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { asBytes, asDictionary, asInteger, decode, encode } from "./bencode.ts";
import type { BDictionary } from "./bencode.ts";

// Single-file torrents only.
export class Torrent {
  readonly trackerUrl: string;
  readonly infoHash: Buffer;
  readonly length: number;
  readonly pieceLength: number;
  readonly pieceHashes: Buffer[];

  constructor(trackerUrl: string, infoHash: Buffer, length: number, pieceLength: number, pieceHashes: Buffer[]) {
    this.trackerUrl = trackerUrl;
    this.infoHash = infoHash;
    this.length = length;
    this.pieceLength = pieceLength;
    this.pieceHashes = pieceHashes;
  }

  static fromFile(path: string): Torrent {
    const metainfo = asDictionary(decode(readFileSync(path)), "the torrent file");
    const announce = asBytes(metainfo.get("announce"), "announce").toString("utf8");
    const info = asDictionary(metainfo.get("info"), "info");
    return Torrent.fromInfo(announce, info, sha1(encode(info)));
  }

  static fromInfo(trackerUrl: string, info: BDictionary, infoHash: Buffer): Torrent {
    const pieces = asBytes(info.get("pieces"), "pieces");
    const hashes: Buffer[] = [];
    for (let i = 0; i < pieces.length; i += 20) {
      hashes.push(Buffer.from(pieces.subarray(i, i + 20)));
    }
    const length = asInteger(info.get("length"), "length");
    const pieceLength = asInteger(info.get("piece length"), "piece length");
    return new Torrent(trackerUrl, infoHash, length, pieceLength, hashes);
  }

  sizeOfPiece(index: number): number {
    return Math.min(this.pieceLength, this.length - index * this.pieceLength);
  }

  describe(): string {
    return [
      `Tracker URL: ${this.trackerUrl}`,
      `Length: ${this.length}`,
      `Info Hash: ${hex(this.infoHash)}`,
      `Piece Length: ${this.pieceLength}`,
      "Piece Hashes:",
      ...this.pieceHashes.map(hex),
    ].join("\n");
  }
}

export function sha1(data: Uint8Array): Buffer {
  return createHash("sha1").update(data).digest();
}

export function hex(bytes: Uint8Array): string {
  return Buffer.from(bytes).toString("hex");
}
