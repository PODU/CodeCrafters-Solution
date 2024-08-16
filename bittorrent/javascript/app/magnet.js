const HASH_PREFIX = "urn:btih:";

/** A magnet link: magnet:?xt=urn:btih:<hex info hash>&dn=<name>&tr=<tracker url> */
export class Magnet {
  constructor(infoHash, name, trackerUrl) {
    this.infoHash = infoHash;
    this.name = name;
    this.trackerUrl = trackerUrl;
  }

  static parse(link) {
    if (!link.startsWith("magnet:?")) {
      throw new Error(`not a magnet link: ${link}`);
    }
    let infoHash = null;
    let name = null;
    let tracker = null;
    for (const parameter of link.substring("magnet:?".length).split("&")) {
      const equals = parameter.indexOf("=");
      if (equals < 0) {
        continue;
      }
      const key = parameter.substring(0, equals);
      const value = formDecode(parameter.substring(equals + 1));
      if (key === "xt") {
        if (value.startsWith(HASH_PREFIX)) {
          infoHash = parseHex(value.substring(HASH_PREFIX.length));
        }
      } else if (key === "dn") {
        name = value;
      } else if (key === "tr") {
        tracker ??= value; // we only use the first tracker
      }
    }
    if (infoHash === null) {
      throw new Error("magnet link has no xt=urn:btih: info hash");
    }
    return new Magnet(infoHash, name, tracker);
  }
}

/** Like Java's URLDecoder: + is a space, %XX is a byte, and the bytes are UTF-8. */
function formDecode(text) {
  try {
    return decodeURIComponent(text.replace(/\+/g, " "));
  } catch {
    throw new Error(`badly escaped magnet parameter: ${text}`);
  }
}

function parseHex(text) {
  if (!/^(?:[0-9a-fA-F]{2})*$/.test(text)) {
    throw new Error(`info hash isn't hex: ${text}`);
  }
  return Buffer.from(text, "hex");
}
