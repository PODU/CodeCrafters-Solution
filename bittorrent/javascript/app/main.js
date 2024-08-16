import { decode } from "./bencode.js";
import { Downloader } from "./downloader.js";
import { Magnet } from "./magnet.js";
import { PeerConnection } from "./peer_connection.js";
import { Torrent, hex } from "./torrent.js";
import * as Tracker from "./tracker.js";

// Magnet links don't tell us the file size, but trackers want a "left" value, and any non-zero one does.
const UNKNOWN_LENGTH = 999;

class UsageError extends Error {}

async function main() {
  const args = process.argv.slice(2);
  if (args.length < 2) {
    process.stderr.write("Usage: ./your_program.sh <command> [args...]\n");
    process.exitCode = 1;
    return;
  }

  try {
    switch (args[0]) {
      case "decode":
        print(toJson(decode(Buffer.from(args[1], "utf8"))));
        break;
      case "info":
        print(Torrent.fromFile(args[1]).describe());
        break;
      case "peers": {
        const torrent = Torrent.fromFile(args[1]);
        for (const peer of await Tracker.peers(torrent.trackerUrl, torrent.infoHash, torrent.length)) {
          print(Tracker.describe(peer));
        }
        break;
      }
      case "handshake": {
        const torrent = Torrent.fromFile(args[1]);
        const connection = await PeerConnection.open(parsePeer(arg(args, 2)), torrent.infoHash, false);
        connection.close();
        print(`Peer ID: ${hex(connection.remotePeerId)}`);
        break;
      }
      case "download_piece": {
        const torrent = Torrent.fromFile(arg(args, 3));
        await (await downloaderFor(torrent, false)).downloadPiece(pieceIndex(arg(args, 4)), args[2]);
        break;
      }
      case "download": {
        const torrent = Torrent.fromFile(arg(args, 3));
        await (await downloaderFor(torrent, false)).downloadAll(args[2]);
        break;
      }
      case "magnet_parse": {
        const magnet = Magnet.parse(args[1]);
        print(`Tracker URL: ${magnet.trackerUrl}`);
        print(`Info Hash: ${hex(magnet.infoHash)}`);
        break;
      }
      case "magnet_handshake":
        await magnetHandshake(Magnet.parse(args[1]));
        break;
      case "magnet_info":
        print((await magnetTorrent(Magnet.parse(args[1]))).describe());
        break;
      case "magnet_download_piece": {
        const torrent = await magnetTorrent(Magnet.parse(arg(args, 3)));
        await (await downloaderFor(torrent, true)).downloadPiece(pieceIndex(arg(args, 4)), args[2]);
        break;
      }
      case "magnet_download": {
        const torrent = await magnetTorrent(Magnet.parse(arg(args, 3)));
        await (await downloaderFor(torrent, true)).downloadAll(args[2]);
        break;
      }
      default:
        process.stderr.write(`Unknown command: ${args[0]}\n`);
        process.exitCode = 1;
    }
  } catch (error) {
    process.stderr.write(`Error: ${error.message}\n`);
    // Not process.exit(): that can cut off output still on its way out of a pipe.
    process.exitCode = 1;
  }
}

function print(line) {
  process.stdout.write(`${line}\n`);
}

function arg(args, index) {
  if (index >= args.length) {
    throw new UsageError(`${args[0]} needs more arguments`);
  }
  return args[index];
}

function pieceIndex(text) {
  if (!/^\d+$/.test(text)) {
    throw new UsageError(`bad piece index: ${text}`);
  }
  return Number(text);
}

async function downloaderFor(torrent, withExtensions) {
  const peers = await Tracker.peers(torrent.trackerUrl, torrent.infoHash, torrent.length);
  return new Downloader(torrent, peers, withExtensions);
}

async function magnetHandshake(magnet) {
  for (const peer of await Tracker.peers(magnet.trackerUrl, magnet.infoHash, UNKNOWN_LENGTH)) {
    let connection = null;
    try {
      connection = await PeerConnection.open(peer, magnet.infoHash, true);
      await connection.exchangeExtensionHandshakes();
      print(`Peer ID: ${hex(connection.remotePeerId)}`);
      if (connection.remoteMetadataExtensionId !== null) {
        print(`Peer Metadata Extension ID: ${connection.remoteMetadataExtensionId}`);
      }
      return;
    } catch (error) {
      process.stderr.write(`Skipping peer ${Tracker.describe(peer)}: ${error.message}\n`);
    } finally {
      connection?.close();
    }
  }
  throw new Error("couldn't complete a handshake with any peer");
}

/** Turns a magnet link into a full torrent by asking peers for the info dictionary, one peer at a time. */
async function magnetTorrent(magnet) {
  for (const peer of await Tracker.peers(magnet.trackerUrl, magnet.infoHash, UNKNOWN_LENGTH)) {
    let connection = null;
    try {
      connection = await PeerConnection.open(peer, magnet.infoHash, true);
      await connection.exchangeExtensionHandshakes();
      const info = await connection.fetchMetadata(magnet.infoHash);
      return Torrent.fromInfo(magnet.trackerUrl, info, magnet.infoHash);
    } catch (error) {
      process.stderr.write(`Skipping peer ${Tracker.describe(peer)}: ${error.message}\n`);
    } finally {
      connection?.close();
    }
  }
  throw new Error("no peer would give us the torrent's metadata");
}

function parsePeer(text) {
  const colon = text.lastIndexOf(":");
  const port = Number(text.substring(colon + 1));
  if (colon < 0 || !Number.isInteger(port) || port < 0 || port > 65535) {
    throw new UsageError(`expected <ip>:<port>, got ${text}`);
  }
  return { host: text.substring(0, colon), port };
}

/**
 * Prints a decoded value as compact JSON, the way Gson does in the Java version:
 * byte strings become UTF-8 text, and dictionaries come out in key order.
 */
function toJson(value) {
  if (Buffer.isBuffer(value)) {
    return quote(value.toString("utf8"));
  }
  if (Array.isArray(value)) {
    return `[${value.map(toJson).join(",")}]`;
  }
  if (value instanceof Map) {
    // Keys were kept as Latin-1 to preserve their bytes. Read those bytes as UTF-8 for display.
    const entries = [...value.keys()]
      .sort()
      .map((key) => `${quote(Buffer.from(key, "latin1").toString("utf8"))}:${toJson(value.get(key))}`);
    return `{${entries.join(",")}}`;
  }
  return String(value); // number or bigint
}

/** JSON string escaping as Gson does it with HTML escaping off. */
function quote(text) {
  const escaped = text.replace(/["\\\u0000-\u001f\u2028\u2029]/g, (c) => {
    switch (c) {
      case '"': return '\\"';
      case "\\": return "\\\\";
      case "\t": return "\\t";
      case "\b": return "\\b";
      case "\n": return "\\n";
      case "\r": return "\\r";
      case "\f": return "\\f";
      default: return `\\u${c.charCodeAt(0).toString(16).padStart(4, "0")}`;
    }
  });
  return `"${escaped}"`;
}

main();
