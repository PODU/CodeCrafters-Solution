import http from "node:http";
import https from "node:https";
import { decode } from "./bencode.js";
import { OUR_PEER_ID_TEXT } from "./peer_connection.js";
import { dictionary } from "./torrent.js";

const MAX_REDIRECTS = 5;
const TIMEOUT_MS = 20_000;

/** Asks an HTTP tracker which peers have the torrent. Resolves to [{ host, port }]. */
export async function peers(trackerUrl, infoHash, bytesLeft) {
  if (!trackerUrl) {
    throw new Error("no tracker URL to ask for peers");
  }
  const query =
    `info_hash=${percentEncode(infoHash)}` +
    `&peer_id=${OUR_PEER_ID_TEXT}` +
    "&port=6881&uploaded=0&downloaded=0" +
    `&left=${bytesLeft}` +
    "&compact=1";
  const url = trackerUrl + (trackerUrl.includes("?") ? "&" : "?") + query;

  const { status, body } = await get(url, MAX_REDIRECTS);
  if (status !== 200) {
    throw new Error(`tracker answered with HTTP ${status}`);
  }

  const answer = dictionary(decode(body), "tracker response");
  const reason = answer.get("failure reason");
  if (Buffer.isBuffer(reason)) {
    throw new Error(`tracker refused: ${reason.toString("utf8")}`);
  }
  const compact = answer.get("peers");
  if (!Buffer.isBuffer(compact)) {
    throw new Error("tracker response has no compact peer list");
  }
  return decodeCompactPeers(compact);
}

/** A GET that follows redirects and collects the whole body. */
function get(url, redirectsLeft) {
  return new Promise((resolve, reject) => {
    const target = new URL(url);
    const client = target.protocol === "https:" ? https : http;
    // No keep-alive agent: one request per announce, and nothing left open afterwards.
    const request = client.get(target, { agent: false }, (response) => {
      const { statusCode, headers } = response;
      if (statusCode >= 300 && statusCode < 400 && headers.location && redirectsLeft > 0) {
        response.resume();
        resolve(get(new URL(headers.location, target).href, redirectsLeft - 1));
        return;
      }
      const chunks = [];
      response.on("data", (chunk) => chunks.push(chunk));
      response.on("end", () => resolve({ status: statusCode, body: Buffer.concat(chunks) }));
      response.on("error", reject);
    });
    request.setTimeout(TIMEOUT_MS, () => request.destroy(new Error("tracker timed out")));
    request.on("error", reject);
  });
}

/** Compact format: 6 bytes per peer, a 4-byte IPv4 address then a 2-byte big-endian port. */
function decodeCompactPeers(compact) {
  const list = [];
  for (let i = 0; i + 6 <= compact.length; i += 6) {
    const host = `${compact[i]}.${compact[i + 1]}.${compact[i + 2]}.${compact[i + 3]}`;
    list.push({ host, port: compact.readUInt16BE(i + 4) });
  }
  return list;
}

/** URL-encodes raw bytes. The info hash is binary, so encodeURIComponent (which wants text) won't do. */
function percentEncode(bytes) {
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

export function describe(peer) {
  return `${peer.host}:${peer.port}`;
}
