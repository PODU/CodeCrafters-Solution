/** A magnet link: magnet:?xt=urn:btih:<hex info hash>&dn=<name>&tr=<tracker url> */
export interface Magnet {
  infoHash: Buffer;
  name: string | null;
  trackerUrl: string | null;
}

const PREFIX = "magnet:?";
const HASH_PREFIX = "urn:btih:";

export function parseMagnet(link: string): Magnet {
  if (!link.startsWith(PREFIX)) {
    throw new Error(`not a magnet link: ${link}`);
  }
  let infoHash: Buffer | null = null;
  let name: string | null = null;
  let tracker: string | null = null;
  for (const parameter of link.slice(PREFIX.length).split("&")) {
    const equals = parameter.indexOf("=");
    if (equals < 0) {
      continue;
    }
    const key = parameter.slice(0, equals);
    const value = formDecode(parameter.slice(equals + 1));
    switch (key) {
      case "xt":
        if (value.startsWith(HASH_PREFIX)) {
          infoHash = parseHex(value.slice(HASH_PREFIX.length));
        }
        break;
      case "dn":
        name = value;
        break;
      case "tr":
        tracker ??= value; // first one wins
        break;
    }
  }
  if (infoHash === null) {
    throw new Error("magnet link has no xt=urn:btih: info hash");
  }
  return { infoHash, name, trackerUrl: tracker };
}

/** Like Java's URLDecoder: + is a space, and %XX escapes are UTF-8. */
function formDecode(text: string): string {
  try {
    return decodeURIComponent(text.replace(/\+/g, " "));
  } catch {
    throw new Error(`bad percent-encoding in magnet link: ${text}`);
  }
}

function parseHex(text: string): Buffer {
  if (!/^(?:[0-9a-fA-F]{2})*$/.test(text)) {
    throw new Error(`not a hex info hash: ${text}`);
  }
  return Buffer.from(text, "hex");
}
