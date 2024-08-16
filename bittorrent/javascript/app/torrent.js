import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { decode, encode } from "./bencode.js";

/** What we need to know about a single-file torrent, whether it came from a .torrent file or a magnet link. */
export class Torrent {
  constructor(trackerUrl, infoHash, length, pieceLength, pieceHashes) {
    this.trackerUrl = trackerUrl;
    this.infoHash = infoHash;
    this.length = length;
    this.pieceLength = pieceLength;
    this.pieceHashes = pieceHashes;
  }

  static fromFile(path) {
    const metainfo = dictionary(decode(readFileSync(path)), "torrent file");
    const announce = metainfo.get("announce");
    if (!Buffer.isBuffer(announce)) {
      throw new Error("torrent file has no announce URL");
    }
    const info = dictionary(metainfo.get("info"), "info");
    // The info hash is the SHA-1 of the info dictionary exactly as bencoded.
    return Torrent.fromInfo(announce.toString("utf8"), info, sha1(encode(info)));
  }

  /** For magnet links, where the info dictionary arrives from a peer instead of a file. */
  static fromInfo(trackerUrl, info, infoHash) {
    const pieces = info.get("pieces");
    const length = info.get("length");
    const pieceLength = info.get("piece length");
    if (length === undefined && info.has("files")) {
      throw new Error("multi-file torrents aren't supported");
    }
    if (!Buffer.isBuffer(pieces) || length === undefined || pieceLength === undefined) {
      throw new Error("info dictionary is missing pieces, length or piece length");
    }
    const hashes = [];
    for (let i = 0; i + 20 <= pieces.length; i += 20) {
      hashes.push(pieces.subarray(i, i + 20));
    }
    return new Torrent(trackerUrl, infoHash, Number(length), Number(pieceLength), hashes);
  }

  /** Every piece is pieceLength long except the last, which gets whatever is left over. */
  sizeOfPiece(index) {
    return Math.min(this.pieceLength, this.length - index * this.pieceLength);
  }

  describe() {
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

export function dictionary(value, what = "value") {
  if (!(value instanceof Map)) {
    throw new Error(`expected ${what} to be a bencoded dictionary`);
  }
  return value;
}

export function sha1(data) {
  return createHash("sha1").update(data).digest();
}

export function hex(bytes) {
  return Buffer.from(bytes).toString("hex");
}
