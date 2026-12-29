import fs from "node:fs";
import path from "node:path";

// Byte-level BPE tokenizer for the CodeCrafters "Build your own Tokenizer" challenge.

const FIRST_MERGE_ID = 256;

// GPT-2's split pattern, adapted for JavaScript: no possessive quantifiers
// (`++` -> `+`, which matches the same chunks here), and `\s` / `\S` replaced
// by `\p{White_Space}` / `\P{White_Space}` to keep Unicode's whitespace set.
const GPT2_SPLIT =
  /'(?:[sdmt]|ll|ve|re)| ?\p{L}+| ?\p{N}+| ?[^\p{White_Space}\p{L}\p{N}]+|\p{White_Space}+$|\p{White_Space}+(?!\P{White_Space})|\p{White_Space}/gu;

const pairKey = (a, b) => a * 0x100000 + b; // IDs stay well below 2^20

function topPair(ids) {
  // Map iterates in insertion order, so ties go to the first-seen pair.
  const counts = new Map();
  for (let i = 0; i + 1 < ids.length; i++) {
    const key = pairKey(ids[i], ids[i + 1]);
    const entry = counts.get(key);
    if (entry) entry.count++;
    else counts.set(key, { pair: [ids[i], ids[i + 1]], count: 1 });
  }
  let best = null;
  for (const entry of counts.values()) {
    if (best === null || entry.count > best.count) best = entry;
  }
  return best && best.pair;
}

function merge(ids, [left, right], newId) {
  const out = [];
  for (let i = 0; i < ids.length; ) {
    if (i + 1 < ids.length && ids[i] === left && ids[i + 1] === right) {
      out.push(newId);
      i += 2;
    } else {
      out.push(ids[i]);
      i += 1;
    }
  }
  return out;
}

function train(bytes, numMerges) {
  let ids = Array.from(bytes);
  const merges = [];
  for (let i = 0; i < numMerges; i++) {
    const pair = topPair(ids);
    if (!pair) break;
    ids = merge(ids, pair, FIRST_MERGE_ID + i);
    merges.push(pair);
  }
  return merges;
}

function mergeRanks(merges) {
  const ranks = new Map();
  merges.forEach(([a, b], rank) => {
    const key = pairKey(a, b);
    if (!ranks.has(key)) ranks.set(key, rank);
  });
  return ranks;
}

function encodeIds(ids, ranks) {
  while (ids.length >= 2) {
    let bestRank = Infinity;
    let best = null;
    for (let i = 0; i + 1 < ids.length; i++) {
      const rank = ranks.get(pairKey(ids[i], ids[i + 1]));
      if (rank !== undefined && rank < bestRank) {
        bestRank = rank;
        best = [ids[i], ids[i + 1]];
      }
    }
    if (best === null) break;
    ids = merge(ids, best, FIRST_MERGE_ID + bestRank);
  }
  return ids;
}

const utf8Decoder = new TextDecoder("utf-8", { ignoreBOM: true });
const utf8Encoder = new TextEncoder();

function gpt2Chunks(text) {
  return text.match(GPT2_SPLIT) ?? [];
}

function encode(bytes, merges, pretokenize) {
  const ranks = mergeRanks(merges);
  if (!pretokenize) return encodeIds(Array.from(bytes), ranks);
  const out = [];
  for (const chunk of gpt2Chunks(utf8Decoder.decode(bytes))) {
    out.push(...encodeIds(Array.from(utf8Encoder.encode(chunk)), ranks));
  }
  return out;
}

function decode(ids, merges) {
  const vocab = [];
  for (let b = 0; b < 256; b++) vocab.push([b]);
  for (const [a, b] of merges) vocab.push([...vocab[a], ...vocab[b]]);
  const buffer = Uint8Array.from(ids.flatMap((id) => vocab[id]));
  // WHATWG's decoder substitutes U+FFFD per Unicode's maximal subpart rule.
  return utf8Decoder.decode(buffer);
}

function byteToUnicode() {
  const table = new Array(256);
  const printable = (b) => (b >= 33 && b <= 126) || (b >= 161 && b <= 172) || (b >= 174 && b <= 255);
  let extra = 0;
  for (let b = 0; b < 256; b++) {
    table[b] = String.fromCodePoint(printable(b) ? b : 256 + extra++);
  }
  return table;
}

function loadGpt2Merges(file) {
  let lines = fs.readFileSync(file, "utf8").split("\n");
  if (lines.length && lines[0].startsWith("#version")) lines = lines.slice(1);
  const ranks = new Map();
  for (let line of lines) {
    if (line.endsWith("\r")) line = line.slice(0, -1);
    if (line === "") continue;
    const space = line.indexOf(" ");
    const key = line.slice(0, space) + " " + line.slice(space + 1);
    if (!ranks.has(key)) ranks.set(key, ranks.size);
  }
  return ranks;
}

function bpeSymbols(symbols, ranks) {
  while (symbols.length >= 2) {
    let bestRank = Infinity;
    let bestIndex = -1;
    for (let i = 0; i + 1 < symbols.length; i++) {
      const rank = ranks.get(symbols[i] + " " + symbols[i + 1]);
      if (rank !== undefined && rank < bestRank) {
        bestRank = rank;
        bestIndex = i;
      }
    }
    if (bestIndex < 0) break;
    const left = symbols[bestIndex];
    const right = symbols[bestIndex + 1];
    const merged = [];
    for (let i = 0; i < symbols.length; ) {
      if (i + 1 < symbols.length && symbols[i] === left && symbols[i + 1] === right) {
        merged.push(left + right);
        i += 2;
      } else {
        merged.push(symbols[i]);
        i += 1;
      }
    }
    symbols = merged;
  }
  return symbols;
}

function encodeGpt2(bytes, vocabDir) {
  const vocab = new Map(Object.entries(JSON.parse(fs.readFileSync(path.join(vocabDir, "vocab.json"), "utf8"))));
  const ranks = loadGpt2Merges(path.join(vocabDir, "merges.txt"));
  const table = byteToUnicode();
  const cache = new Map();
  const out = [];
  for (const chunk of gpt2Chunks(utf8Decoder.decode(bytes))) {
    let ids = cache.get(chunk);
    if (!ids) {
      const symbols = Array.from(utf8Encoder.encode(chunk), (b) => table[b]);
      ids = bpeSymbols(symbols, ranks).map((piece) => {
        const id = vocab.get(piece);
        if (id === undefined) throw new Error(`token ${JSON.stringify(piece)} missing from vocab.json`);
        return id;
      });
      cache.set(chunk, ids);
    }
    out.push(...ids);
  }
  return out;
}

function parseFlags(args) {
  const flags = {};
  for (let i = 0; i < args.length; i += 2) {
    if (!args[i].startsWith("--") || i + 1 >= args.length) throw new Error(`Unexpected argument ${args[i]}`);
    flags[args[i]] = args[i + 1];
  }
  return flags;
}

const readJson = (file) => JSON.parse(fs.readFileSync(file, "utf8"));
const emit = (value) => process.stdout.write(JSON.stringify(value) + "\n");

function main() {
  const [command, file, ...rest] = process.argv.slice(2);
  if (!command || !file) {
    console.error("usage: your_program.sh <command> <file> [--flag value ...]");
    process.exit(1);
  }
  const flags = parseFlags(rest);

  switch (command) {
    case "bytes":
      emit(Array.from(fs.readFileSync(file)));
      break;
    case "top-pair":
      emit(topPair(readJson(file)));
      break;
    case "merge":
      emit(merge(readJson(file), flags["--pair"].split(",").map(Number), FIRST_MERGE_ID));
      break;
    case "train":
      emit(train(fs.readFileSync(file), Number(flags["--num-merges"])));
      break;
    case "encode": {
      const bytes = fs.readFileSync(file);
      if (flags["--vocab"] !== undefined) emit(encodeGpt2(bytes, flags["--vocab"]));
      else emit(encode(bytes, readJson(flags["--merges"]), flags["--pretokenize"] === "gpt2"));
      break;
    }
    case "decode":
      emit(decode(readJson(file), readJson(flags["--merges"])));
      break;
    default:
      console.error(`Unknown command ${command}`);
      process.exit(1);
  }
}

main();
