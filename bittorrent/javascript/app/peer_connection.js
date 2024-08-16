import { randomInt } from "node:crypto";
import net from "node:net";
import { decode, decodePrefix, encode } from "./bencode.js";
import { dictionary, sha1 } from "./torrent.js";

// Picked once per run. Letters and digits only, so it can go into the tracker URL as-is.
export const OUR_PEER_ID_TEXT = randomPeerId();
const OUR_PEER_ID = Buffer.from(OUR_PEER_ID_TEXT, "ascii");

const PROTOCOL = Buffer.from("BitTorrent protocol", "ascii");
const BLOCK_SIZE = 16 * 1024;
const MAX_PENDING_REQUESTS = 5;
const MAX_MESSAGE_LENGTH = 16 * 1024 * 1024; // far more than any message we expect

const CONNECT_TIMEOUT_MS = 10_000;
const IDLE_TIMEOUT_MS = 30_000; // a peer that goes quiet this long isn't coming back

// The ID we ask peers to use when they send us ut_metadata messages. Any value from 1 to 255 works.
const OUR_METADATA_EXTENSION_ID = 16;

// Message IDs from the spec.
const CHOKE = 0;
const UNCHOKE = 1;
const INTERESTED = 2;
const BITFIELD = 5;
const REQUEST = 6;
const PIECE = 7;
const EXTENDED = 20;

/**
 * Turns the socket's stream of chunks into "give me exactly n bytes" reads,
 * the way DataInputStream.readFully does in the Java version.
 */
class SocketReader {
  constructor(socket) {
    this.chunks = [];
    this.buffered = 0;
    this.waiting = null;
    this.error = null;
    socket.on("data", (chunk) => {
      this.chunks.push(chunk);
      this.buffered += chunk.length;
      this.pump();
    });
    socket.on("error", (error) => this.fail(error));
    socket.on("end", () => this.fail(new Error("peer closed the connection")));
    socket.on("close", () => this.fail(new Error("connection closed")));
  }

  read(n) {
    return new Promise((resolve, reject) => {
      this.waiting = { n, resolve, reject };
      this.pump();
    });
  }

  fail(error) {
    this.error ??= error;
    this.pump();
  }

  pump() {
    const waiting = this.waiting;
    if (!waiting) {
      return;
    }
    if (this.buffered >= waiting.n) {
      this.waiting = null;
      waiting.resolve(this.take(waiting.n));
    } else if (this.error) {
      this.waiting = null;
      waiting.reject(this.error);
    }
  }

  take(n) {
    const first = this.chunks[0];
    this.buffered -= n;
    if (first && first.length >= n) {
      // The common case: everything we want is in one chunk.
      if (first.length === n) {
        this.chunks.shift();
      } else {
        this.chunks[0] = first.subarray(n);
      }
      return first.subarray(0, n);
    }
    const out = Buffer.allocUnsafe(n);
    let offset = 0;
    while (offset < n) {
      const chunk = this.chunks[0];
      const count = Math.min(chunk.length, n - offset);
      chunk.copy(out, offset, 0, count);
      offset += count;
      if (count === chunk.length) {
        this.chunks.shift();
      } else {
        this.chunks[0] = chunk.subarray(count);
      }
    }
    return out;
  }
}

/** One TCP connection to one peer, speaking the BitTorrent peer protocol (BEP 3) and the extension protocol (BEP 10). */
export class PeerConnection {
  constructor(socket) {
    this.socket = socket;
    this.reader = new SocketReader(socket);
    this.remotePeerId = null;
    this.remoteSupportsExtensions = false;
    this.remoteMetadataExtensionId = null; // the peer's ID for ut_metadata, or null if it doesn't support it
    this.sawBitfield = false;
    this.choked = true;
    this.sentInterested = false;
  }

  /** Connects and does the opening handshake. With extensions on, we also say we speak BEP 10. */
  static async open(peer, infoHash, withExtensions) {
    const socket = net.connect({ host: peer.host, port: peer.port });
    const connection = new PeerConnection(socket);
    try {
      await connected(socket);
      socket.setTimeout(IDLE_TIMEOUT_MS, () => socket.destroy(new Error("read timed out")));
      await connection.handshake(infoHash, withExtensions);
      return connection;
    } catch (error) {
      socket.destroy();
      throw error;
    }
  }

  async handshake(infoHash, withExtensions) {
    const reserved = Buffer.alloc(8);
    if (withExtensions) {
      reserved[5] = 0x10; // bit 20 from the right says "I support the extension protocol"
    }
    this.socket.write(
      Buffer.concat([Buffer.from([PROTOCOL.length]), PROTOCOL, reserved, infoHash, OUR_PEER_ID]),
    );

    const protocolLength = (await this.reader.read(1))[0];
    const protocol = await this.reader.read(protocolLength);
    const theirReserved = await this.reader.read(8);
    const theirInfoHash = await this.reader.read(20);
    this.remotePeerId = Buffer.from(await this.reader.read(20));
    if (!protocol.equals(PROTOCOL)) {
      throw new Error("peer didn't answer with a BitTorrent handshake");
    }
    if (!theirInfoHash.equals(infoHash)) {
      throw new Error("peer is serving a different torrent");
    }
    this.remoteSupportsExtensions = (theirReserved[5] & 0x10) !== 0;
  }

  /**
   * Waits for the peer's bitfield, then trades extension handshakes if the
   * peer supports them. Afterwards we know which ID it wants for ut_metadata.
   */
  async exchangeExtensionHandshakes() {
    while (!this.sawBitfield) {
      await this.nextMessage();
    }
    if (!this.remoteSupportsExtensions) {
      return;
    }
    const handshake = encode(new Map([["m", new Map([["ut_metadata", OUR_METADATA_EXTENSION_ID]])]]));
    this.send(EXTENDED, Buffer.concat([Buffer.from([0]), handshake]));
    while (this.remoteMetadataExtensionId === null) {
      await this.nextMessage();
    }
  }

  /** Asks for the torrent's info dictionary over ut_metadata (BEP 9), and checks it against the info hash. */
  async fetchMetadata(infoHash) {
    if (this.remoteMetadataExtensionId === null) {
      throw new Error("peer doesn't support the metadata extension");
    }
    const request = encode(new Map([["msg_type", 0], ["piece", 0]]));
    this.send(EXTENDED, Buffer.concat([Buffer.from([this.remoteMetadataExtensionId]), request]));

    while (true) {
      const { id, payload } = await this.nextMessage();
      if (id !== EXTENDED || payload.length === 0 || payload[0] !== OUR_METADATA_EXTENSION_ID) {
        continue;
      }
      // The payload is a bencoded header, and the metadata itself follows straight after it.
      const body = payload.subarray(1);
      const { value, end } = decodePrefix(body);
      const header = dictionary(value, "metadata header");
      if (Number(header.get("msg_type")) !== 1) {
        throw new Error("peer rejected our metadata request");
      }
      const metadata = body.subarray(end);
      if (!sha1(metadata).equals(infoHash)) {
        throw new Error("metadata from peer doesn't match the info hash");
      }
      return dictionary(decode(metadata), "metadata");
    }
  }

  /** Downloads one piece in 16 KiB blocks, keeping a few requests in flight, and checks its hash. */
  async downloadPiece(index, size, expectedHash) {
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
      // Asking for one block at a time means a round trip per block. A few at once keeps the pipe full.
      while (requested < blockCount && requested - received < MAX_PENDING_REQUESTS) {
        const begin = requested * BLOCK_SIZE;
        const request = Buffer.alloc(12);
        request.writeUInt32BE(index, 0);
        request.writeUInt32BE(begin, 4);
        request.writeUInt32BE(Math.min(BLOCK_SIZE, size - begin), 8);
        this.send(REQUEST, request);
        requested++;
      }

      const { id, payload } = await this.nextMessage();
      if (id === CHOKE) {
        throw new Error("peer choked us mid-piece");
      }
      if (id !== PIECE || payload.length < 8) {
        continue;
      }
      const pieceIndex = payload.readUInt32BE(0);
      const begin = payload.readUInt32BE(4);
      if (pieceIndex === index) {
        const block = payload.subarray(8);
        if (begin + block.length > size) {
          throw new Error(`peer sent a block past the end of piece ${index}`);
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

  /**
   * Reads the next message, skipping keep-alives, and keeps track of the
   * state messages (choke, unchoke, bitfield, extension handshake) along the way.
   */
  async nextMessage() {
    while (true) {
      const length = (await this.reader.read(4)).readUInt32BE(0);
      if (length === 0) {
        continue; // keep-alive
      }
      if (length > MAX_MESSAGE_LENGTH) {
        throw new Error(`peer sent a ${length}-byte message`);
      }
      // The reader waits until the whole message is here, however TCP splits it up.
      const message = await this.reader.read(length);
      const id = message[0];
      const payload = message.subarray(1);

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

  rememberExtensionIds(payload) {
    const handshake = dictionary(decode(payload.subarray(1)), "extension handshake");
    const extensions = handshake.get("m");
    const id = extensions instanceof Map ? extensions.get("ut_metadata") : undefined;
    if (typeof id === "number") {
      this.remoteMetadataExtensionId = id;
    }
  }

  send(id, payload) {
    const header = Buffer.alloc(5);
    header.writeUInt32BE(payload.length + 1, 0);
    header[4] = id;
    this.socket.write(Buffer.concat([header, payload]));
  }

  close() {
    this.socket.destroy();
  }
}

/** Resolves once the socket connects, or rejects if it errors or takes too long. */
function connected(socket) {
  return new Promise((resolve, reject) => {
    const timer = setTimeout(() => socket.destroy(new Error("connect timed out")), CONNECT_TIMEOUT_MS);
    const done = (error) => {
      clearTimeout(timer);
      socket.off("connect", onConnect);
      socket.off("error", onError);
      socket.off("close", onClose);
      if (error) {
        reject(error);
      } else {
        resolve();
      }
    };
    const onConnect = () => done();
    const onError = (error) => done(error);
    const onClose = () => done(new Error("connection closed"));
    socket.once("connect", onConnect);
    socket.once("error", onError);
    socket.once("close", onClose);
  });
}

function randomPeerId() {
  const alphabet = "abcdefghijklmnopqrstuvwxyz0123456789";
  let id = "-JS0001-"; // a client tag, as the common peer ID convention suggests
  while (id.length < 20) {
    id += alphabet[randomInt(alphabet.length)];
  }
  return id;
}
