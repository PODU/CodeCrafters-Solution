import { decode } from "./bencode.ts";
import type { BValue } from "./bencode.ts";
import { Downloader, errorMessage } from "./downloader.ts";
import { parseMagnet } from "./magnet.ts";
import type { Magnet } from "./magnet.ts";
import { PeerConnection } from "./peer.ts";
import { hex, Torrent } from "./torrent.ts";
import { describePeer, fetchPeers } from "./tracker.ts";
import type { Peer } from "./tracker.ts";

// Magnet links don't tell us the file size, but trackers want a "left" value, and any non-zero one does.
const UNKNOWN_LENGTH = 999;

async function main(args: string[]): Promise<void> {
  const command = args[0];
  const arg = (index: number): string => {
    const value = args[index];
    if (value === undefined) {
      throw new Error(`${command} needs more arguments`);
    }
    return value;
  };

  switch (command) {
    case "decode":
      console.log(toJson(decode(Buffer.from(arg(1), "utf8"))));
      break;
    case "info":
      console.log(Torrent.fromFile(arg(1)).describe());
      break;
    case "peers": {
      const torrent = Torrent.fromFile(arg(1));
      for (const peer of await fetchPeers(torrent.trackerUrl, torrent.infoHash, torrent.length)) {
        console.log(describePeer(peer));
      }
      break;
    }
    case "handshake": {
      const torrent = Torrent.fromFile(arg(1));
      const connection = await PeerConnection.open(parsePeer(arg(2)), torrent.infoHash, false);
      try {
        console.log(`Peer ID: ${hex(connection.remotePeerId)}`);
      } finally {
        connection.close();
      }
      break;
    }
    case "download_piece": {
      const torrent = Torrent.fromFile(arg(3));
      await (await downloaderFor(torrent, false)).downloadPiece(parseIndex(arg(4)), arg(2));
      break;
    }
    case "download": {
      const torrent = Torrent.fromFile(arg(3));
      await (await downloaderFor(torrent, false)).downloadAll(arg(2));
      break;
    }
    case "magnet_parse": {
      const magnet = parseMagnet(arg(1));
      console.log(`Tracker URL: ${magnet.trackerUrl}`);
      console.log(`Info Hash: ${hex(magnet.infoHash)}`);
      break;
    }
    case "magnet_handshake":
      await magnetHandshake(parseMagnet(arg(1)));
      break;
    case "magnet_info":
      console.log((await magnetTorrent(parseMagnet(arg(1)))).describe());
      break;
    case "magnet_download_piece": {
      const torrent = await magnetTorrent(parseMagnet(arg(3)));
      await (await downloaderFor(torrent, true)).downloadPiece(parseIndex(arg(4)), arg(2));
      break;
    }
    case "magnet_download": {
      const torrent = await magnetTorrent(parseMagnet(arg(3)));
      await (await downloaderFor(torrent, true)).downloadAll(arg(2));
      break;
    }
    default:
      console.error(`Unknown command: ${command}`);
      process.exit(1);
  }
}

async function downloaderFor(torrent: Torrent, withExtensions: boolean): Promise<Downloader> {
  const peers = await fetchPeers(torrent.trackerUrl, torrent.infoHash, torrent.length);
  return new Downloader(torrent, peers, withExtensions);
}

function trackerOf(magnet: Magnet): string {
  if (magnet.trackerUrl === null) {
    throw new Error("magnet link has no tr= tracker URL");
  }
  return magnet.trackerUrl;
}

async function magnetHandshake(magnet: Magnet): Promise<void> {
  for (const peer of await fetchPeers(trackerOf(magnet), magnet.infoHash, UNKNOWN_LENGTH)) {
    let connection: PeerConnection | null = null;
    try {
      connection = await PeerConnection.open(peer, magnet.infoHash, true);
      await connection.exchangeExtensionHandshakes();
      console.log(`Peer ID: ${hex(connection.remotePeerId)}`);
      if (connection.remoteMetadataExtensionId !== null) {
        console.log(`Peer Metadata Extension ID: ${connection.remoteMetadataExtensionId}`);
      }
      return;
    } catch (error) {
      console.error(`Skipping peer ${describePeer(peer)}: ${errorMessage(error)}`);
    } finally {
      connection?.close();
    }
  }
  throw new Error("couldn't complete a handshake with any peer");
}

// Asks peers, one at a time, for the info dictionary.
async function magnetTorrent(magnet: Magnet): Promise<Torrent> {
  const trackerUrl = trackerOf(magnet);
  for (const peer of await fetchPeers(trackerUrl, magnet.infoHash, UNKNOWN_LENGTH)) {
    let connection: PeerConnection | null = null;
    try {
      connection = await PeerConnection.open(peer, magnet.infoHash, true);
      await connection.exchangeExtensionHandshakes();
      return Torrent.fromInfo(trackerUrl, await connection.fetchMetadata(magnet.infoHash), magnet.infoHash);
    } catch (error) {
      console.error(`Skipping peer ${describePeer(peer)}: ${errorMessage(error)}`);
    } finally {
      connection?.close();
    }
  }
  throw new Error("no peer would give us the torrent's metadata");
}

function parsePeer(text: string): Peer {
  const colon = text.lastIndexOf(":");
  const port = Number(text.slice(colon + 1));
  if (colon < 0 || !Number.isInteger(port) || port < 0 || port > 65535) {
    throw new Error(`not a peer address: ${text}`);
  }
  return { host: text.slice(0, colon), port };
}

function parseIndex(text: string): number {
  if (!/^\d+$/.test(text)) {
    throw new Error(`not a piece index: ${text}`);
  }
  return Number(text);
}

// Compact JSON; byte strings are read as UTF-8.
function toJson(value: BValue): string {
  if (Buffer.isBuffer(value)) {
    return jsonString(value.toString("utf8"));
  }
  if (typeof value === "number") {
    return String(value);
  }
  if (Array.isArray(value)) {
    return `[${value.map(toJson).join(",")}]`;
  }
  // Keys are Latin-1 internally; show them as UTF-8. Built by hand because a
  // JS object would hoist integer-like keys to the front.
  const entries = [...value].map(
    ([key, item]) => `${jsonString(Buffer.from(key, "latin1").toString("utf8"))}:${toJson(item)}`,
  );
  return `{${entries.join(",")}}`;
}

const LINE_SEPARATORS = new RegExp(`[${String.fromCharCode(0x2028, 0x2029)}]`, "g");

function jsonString(text: string): string {
  // Same escaping as Gson with HTML escaping off, which also escapes the two JS line separators.
  return JSON.stringify(text).replace(LINE_SEPARATORS, (c) => "\\u" + c.charCodeAt(0).toString(16));
}

const args = process.argv.slice(2);
if (args.length < 2) {
  console.error("Usage: ./your_program.sh <command> [args...]");
  process.exit(1);
}
try {
  await main(args);
} catch (error) {
  console.error(`Error: ${errorMessage(error)}`);
  process.exitCode = 1;
}
