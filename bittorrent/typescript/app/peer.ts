import { randomInt } from "node:crypto";
import { connect } from "node:net";
import type { Socket } from "node:net";
import { asDictionary, asInteger, decode, decodePrefix, encode } from "./bencode.ts";
import type { BDictionary } from "./bencode.ts";
import { sha1 } from "./torrent.ts";
import type { Peer } from "./tracker.ts";

// Alphanumeric only, so it can go into the tracker URL unescaped.
export const OUR_PEER_ID_TEXT = randomPeerId();
const OUR_PEER_ID = Buffer.from(OUR_PEER_ID_TEXT, "ascii");

const PROTOCOL = Buffer.from("BitTorrent protocol", "ascii");
const BLOCK_SIZE = 16 * 1024;
const MAX_PENDING_REQUESTS = 5;
const CONNECT_TIMEOUT_MS = 10_000;
const READ_TIMEOUT_MS = 30_000; // a peer that goes quiet this long isn't coming back

// ID peers should use for ut_metadata messages to us; anything in 1..255 works.
const OUR_METADATA_EXTENSION_ID = 16;

const CHOKE = 0;
const UNCHOKE = 1;
const INTERESTED = 2;
const BITFIELD = 5;
const REQUEST = 6;
const PIECE = 7;
const EXTENDED = 20;

interface Message {
  id: number;
  payload: Buffer;
}

/** Peer wire protocol (BEP 3) plus the extension protocol (BEP 10). */
export class PeerConnection {
  private readonly socket: Socket;

  private chunks: Buffer[] = [];
  private buffered = 0;
  private failure: Error | null = null;
  private wake: (() => void) | null = null;

  private remotePeerIdValue: Buffer = Buffer.alloc(0);
  private remoteSupportsExtensions = false;
  private remoteMetadataExtensionIdValue: number | null = null;
  private sawBitfield = false;
  private choked = true;
  private sentInterested = false;

  private constructor(socket: Socket) {
    this.socket = socket;
    socket.on("data", (chunk: Buffer) => {
      this.chunks.push(chunk);
      this.buffered += chunk.length;
      this.wakeReader();
    });
    socket.on("error", (error: Error) => this.fail(error));
    socket.on("close", () => this.fail(new Error("peer closed the connection")));
  }

  static async open(peer: Peer, infoHash: Buffer, withExtensions: boolean): Promise<PeerConnection> {
    const socket = connect({ host: peer.host, port: peer.port });
    const connection = new PeerConnection(socket);
    try {
      await new Promise<void>((resolve, reject) => {
        const timer = setTimeout(() => reject(new Error("timed out connecting")), CONNECT_TIMEOUT_MS);
        socket.once("connect", () => {
          clearTimeout(timer);
          resolve();
        });
        socket.once("error", (error: Error) => {
          clearTimeout(timer);
          reject(error);
        });
      });
      await connection.handshake(infoHash, withExtensions);
      return connection;
    } catch (error) {
      connection.close();
      throw error;
    }
  }

  private async handshake(infoHash: Buffer, withExtensions: boolean): Promise<void> {
    const reserved = Buffer.alloc(8);
    if (withExtensions) {
      reserved[5] = 0x10; // bit 20 from the right: extension protocol supported
    }
    this.write(Buffer.concat([Buffer.from([PROTOCOL.length]), PROTOCOL, reserved, infoHash, OUR_PEER_ID]));

    const protocolLength = (await this.read(1))[0] ?? 0;
    const protocol = await this.read(protocolLength);
    const theirReserved = await this.read(8);
    const theirInfoHash = await this.read(20);
    this.remotePeerIdValue = await this.read(20);
    if (!protocol.equals(PROTOCOL)) {
      throw new Error("peer didn't answer with a BitTorrent handshake");
    }
    if (!theirInfoHash.equals(infoHash)) {
      throw new Error("peer is serving a different torrent");
    }
    this.remoteSupportsExtensions = ((theirReserved[5] ?? 0) & 0x10) !== 0;
  }

  get remotePeerId(): Buffer {
    return this.remotePeerIdValue;
  }

  // null if the peer doesn't do ut_metadata
  get remoteMetadataExtensionId(): number | null {
    return this.remoteMetadataExtensionIdValue;
  }

  async exchangeExtensionHandshakes(): Promise<void> {
    while (!this.sawBitfield) {
      await this.nextMessage();
    }
    if (!this.remoteSupportsExtensions) {
      return;
    }
    const dictionary = encode(new Map([["m", new Map([["ut_metadata", OUR_METADATA_EXTENSION_ID]])]]));
    this.send(EXTENDED, Buffer.concat([Buffer.from([0]), dictionary]));
    while (this.remoteMetadataExtensionIdValue === null) {
      await this.nextMessage();
    }
  }

  /** ut_metadata (BEP 9). */
  async fetchMetadata(infoHash: Buffer): Promise<BDictionary> {
    const remoteId = this.remoteMetadataExtensionIdValue;
    if (remoteId === null) {
      throw new Error("peer doesn't support the metadata extension");
    }
    const request = encode(
      new Map([
        ["msg_type", 0],
        ["piece", 0],
      ]),
    );
    this.send(EXTENDED, Buffer.concat([Buffer.from([remoteId & 0xff]), request]));

    while (true) {
      const message = await this.nextMessage();
      if (message.id !== EXTENDED || message.payload[0] !== OUR_METADATA_EXTENSION_ID) {
        continue;
      }
      // Bencoded header, then the raw metadata right after it.
      const body = message.payload.subarray(1);
      const { value, end } = decodePrefix(body);
      const header = asDictionary(value, "the metadata header");
      if (asInteger(header.get("msg_type"), "msg_type") !== 1) {
        throw new Error("peer rejected our metadata request");
      }
      const metadata = body.subarray(end);
      if (!sha1(metadata).equals(infoHash)) {
        throw new Error("metadata from peer doesn't match the info hash");
      }
      return asDictionary(decode(metadata), "the metadata");
    }
  }

  async downloadPiece(index: number, size: number, expectedHash: Buffer): Promise<Buffer> {
    if (!this.sentInterested) {
      this.send(INTERESTED, Buffer.alloc(0));
      this.sentInterested = true;
    }
    while (this.choked) {
      await this.nextMessage();
    }

    const piece = Buffer.alloc(size);
    const blockCount = Math.ceil(size / BLOCK_SIZE);
    let requested = 0;
    let received = 0;
    while (received < blockCount) {
      // Pipeline a few requests so we're not paying a round trip per block.
      while (requested < blockCount && requested - received < MAX_PENDING_REQUESTS) {
        const begin = requested * BLOCK_SIZE;
        const request = Buffer.alloc(12);
        request.writeInt32BE(index, 0);
        request.writeInt32BE(begin, 4);
        request.writeInt32BE(Math.min(BLOCK_SIZE, size - begin), 8);
        this.send(REQUEST, request);
        requested++;
      }

      const message = await this.nextMessage();
      if (message.id === CHOKE) {
        throw new Error("peer choked us mid-piece");
      }
      if (message.id !== PIECE || message.payload.length < 8) {
        continue;
      }
      const pieceIndex = message.payload.readInt32BE(0);
      const begin = message.payload.readInt32BE(4);
      const block = message.payload.subarray(8);
      if (pieceIndex === index) {
        if (begin < 0 || begin + block.length > size) {
          throw new Error(`peer sent a block outside piece ${index}`);
        }
        block.copy(piece, begin);
        received++;
      }
    }

    if (!sha1(piece).equals(expectedHash)) {
      throw new Error(`piece ${index} failed its hash check`);
    }
    return piece;
  }

  // Skips keep-alives and tracks choke/bitfield/extension-handshake state as it goes.
  private async nextMessage(): Promise<Message> {
    while (true) {
      const length = (await this.read(4)).readUInt32BE(0);
      if (length === 0) {
        continue; // keep-alive
      }
      const body = await this.read(length);
      const id = body[0] ?? 0;
      const payload = body.subarray(1);

      switch (id) {
        case CHOKE:
          this.choked = true;
          break;
        case UNCHOKE:
          this.choked = false;
          break;
        case BITFIELD:
          this.sawBitfield = true;
          break;
        case EXTENDED:
          if (payload.length > 0 && payload[0] === 0) {
            this.rememberExtensionIds(payload);
          }
          break;
      }
      return { id, payload };
    }
  }

  private rememberExtensionIds(payload: Buffer): void {
    const handshake = asDictionary(decode(payload.subarray(1)), "the extension handshake");
    const extensions = handshake.get("m") ?? new Map();
    if (extensions instanceof Map) {
      const id = extensions.get("ut_metadata");
      if (typeof id === "number") {
        this.remoteMetadataExtensionIdValue = id;
      }
    }
  }

  private send(id: number, payload: Buffer): void {
    const header = Buffer.alloc(5);
    header.writeUInt32BE(payload.length + 1, 0);
    header[4] = id;
    this.write(Buffer.concat([header, payload]));
  }

  private write(data: Buffer): void {
    if (this.failure !== null) {
      throw this.failure;
    }
    this.socket.write(data);
  }

  private async read(count: number): Promise<Buffer> {
    while (this.buffered < count) {
      if (this.failure !== null) {
        throw this.failure;
      }
      await new Promise<void>((resolve) => {
        const timer = setTimeout(() => this.fail(new Error("peer went quiet")), READ_TIMEOUT_MS);
        this.wake = () => {
          clearTimeout(timer);
          resolve();
        };
      });
    }
    const all = this.chunks.length === 1 ? (this.chunks[0] as Buffer) : Buffer.concat(this.chunks);
    const taken = all.subarray(0, count);
    const rest = all.subarray(count);
    this.chunks = rest.length > 0 ? [rest] : [];
    this.buffered = rest.length;
    return taken;
  }

  private wakeReader(): void {
    const wake = this.wake;
    this.wake = null;
    wake?.();
  }

  private fail(error: Error): void {
    if (this.failure === null) {
      this.failure = error;
      this.socket.destroy();
    }
    this.wakeReader();
  }

  close(): void {
    this.fail(new Error("connection closed"));
  }
}

function randomPeerId(): string {
  const alphabet = "abcdefghijklmnopqrstuvwxyz0123456789";
  let id = "-TS0001-"; // Azureus-style client tag
  while (id.length < 20) {
    id += alphabet.charAt(randomInt(alphabet.length));
  }
  return id;
}
