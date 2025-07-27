import { asBytes, asDictionary, decode } from "./bencode.ts";
import { OUR_PEER_ID_TEXT } from "./peer.ts";

export interface Peer {
  host: string;
  port: number;
}

export async function fetchPeers(trackerUrl: string, infoHash: Uint8Array, bytesLeft: number): Promise<Peer[]> {
  const query =
    `info_hash=${percentEncode(infoHash)}` +
    `&peer_id=${OUR_PEER_ID_TEXT}` +
    "&port=6881&uploaded=0&downloaded=0" +
    `&left=${bytesLeft}` +
    "&compact=1";
  const url = trackerUrl + (trackerUrl.includes("?") ? "&" : "?") + query;

  const response = await fetch(url, { redirect: "follow", signal: AbortSignal.timeout(20_000) });
  if (response.status !== 200) {
    throw new Error(`tracker answered with HTTP ${response.status}`);
  }

  const answer = asDictionary(decode(new Uint8Array(await response.arrayBuffer())), "the tracker's answer");
  const reason = answer.get("failure reason");
  if (Buffer.isBuffer(reason)) {
    throw new Error(`tracker refused: ${reason.toString("utf8")}`);
  }
  return decodeCompactPeers(asBytes(answer.get("peers"), "peers"));
}

// Compact format: 4-byte IPv4 address + 2-byte big-endian port per peer.
function decodeCompactPeers(compact: Buffer): Peer[] {
  const peers: Peer[] = [];
  for (let i = 0; i + 6 <= compact.length; i += 6) {
    const host = [...compact.subarray(i, i + 4)].join(".");
    peers.push({ host, port: compact.readUInt16BE(i + 4) });
  }
  return peers;
}

// encodeURIComponent wants text; the info hash is raw bytes.
function percentEncode(bytes: Uint8Array): string {
  let out = "";
  for (const b of bytes) {
    const c = String.fromCharCode(b);
    if (/[A-Za-z0-9\-_.~]/.test(c)) {
      out += c;
    } else {
      out += "%" + b.toString(16).toUpperCase().padStart(2, "0");
    }
  }
  return out;
}

export function describePeer(peer: Peer): string {
  return `${peer.host}:${peer.port}`;
}
