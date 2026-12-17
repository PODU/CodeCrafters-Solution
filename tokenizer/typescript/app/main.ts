import * as fs from "fs";
import * as path from "path";

// Byte-level BPE tokenizer for the CodeCrafters "Build your own Tokenizer" challenge.

type Pair = [number, number];

const FIRST_MERGE_ID = 256;

// GPT-2's split pattern, adapted for JavaScript's engine: `++` -> `+` (no
// possessive quantifiers; the chunks are the same), `\s`/`\S` ->
// `\p{White_Space}`/`\P{White_Space}`, with the `g` and `u` flags.
const GPT2_SPLIT =
  /'(?:[sdmt]|ll|ve|re)| ?\p{L}+| ?\p{N}+| ?[^\p{White_Space}\p{L}\p{N}]+|\p{White_Space}+$|\p{White_Space}+(?!\P{White_Space})|\p{White_Space}/gu;

const pairKey = (a: number, b: number): number => a * 0x100000 + b; // IDs < 2^20

const utf8Decoder = new TextDecoder("utf-8", { ignoreBOM: true });
const utf8Encoder = new TextEncoder();

function topPair(ids: number[]): Pair | null {
  // Map keeps insertion order, so ties go to the first-seen pair.
  const counts = new Map<number, { pair: Pair; count: number }>();
  for (let i = 0; i + 1 < ids.length; i++) {
    const key = pairKey(ids[i], ids[i + 1]);
    const entry = counts.get(key);
    if (entry) entry.count++;
    else counts.set(key, { pair: [ids[i], ids[i + 1]], count: 1 });
  }
  let best: { pair: Pair; count: number } | null = null;
  for (const entry of counts.values()) {
    if (best === null || entry.count > best.count) best = entry;
  }
  return best ? best.pair : null;
}

function merge(ids: number[], [left, right]: Pair, newId: number): number[] {
  const out: number[] = [];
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

function train(bytes: Uint8Array, numMerges: number): Pair[] {
  let ids = Array.from(bytes);
  const merges: Pair[] = [];
  for (let i = 0; i < numMerges; i++) {
    const pair = topPair(ids);
    if (!pair) break;
    ids = merge(ids, pair, FIRST_MERGE_ID + i);
    merges.push(pair);
  }
  return merges;
}

function mergeRanks(merges: Pair[]): Map<number, number> {
  const ranks = new Map<number, number>();
  merges.forEach(([a, b], rank) => {
    const key = pairKey(a, b);
    if (!ranks.has(key)) ranks.set(key, rank);
  });
  return ranks;
}

function encodeIds(ids: number[], ranks: Map<number, number>): number[] {
  while (ids.length >= 2) {
    let bestRank = Infinity;
    let best: Pair | null = null;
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

function gpt2Chunks(text: string): string[] {
  return text.match(GPT2_SPLIT) ?? [];
}

function encode(bytes: Uint8Array, merges: Pair[], pretokenize: boolean): number[] {
  const ranks = mergeRanks(merges);
  if (!pretokenize) return encodeIds(Array.from(bytes), ranks);
  const out: number[] = [];
  for (const chunk of gpt2Chunks(utf8Decoder.decode(bytes))) {
    out.push(...encodeIds(Array.from(utf8Encoder.encode(chunk)), ranks));
  }
  return out;
}

function decode(ids: number[], merges: Pair[]): string {
  const vocab: number[][] = [];
  for (let b = 0; b < 256; b++) vocab.push([b]);
  for (const [a, b] of merges) vocab.push([...vocab[a], ...vocab[b]]);
  const buffer = Uint8Array.from(ids.flatMap((id) => vocab[id]));
  // The WHATWG decoder substitutes U+FFFD per Unicode's maximal subpart rule;
  // ignoreBOM keeps a leading U+FEFF.
  return utf8Decoder.decode(buffer);
}

function byteToUnicode(): string[] {
  const printable = (b: number) => (b >= 33 && b <= 126) || (b >= 161 && b <= 172) || (b >= 174 && b <= 255);
  const table: string[] = [];
  let extra = 0;
  for (let b = 0; b < 256; b++) {
    table.push(String.fromCodePoint(printable(b) ? b : 256 + extra++));
  }
  return table;
}

function loadGpt2Merges(file: string): Map<string, number> {
  let lines = fs.readFileSync(file, "utf8").split("\n");
  if (lines.length && lines[0].startsWith("#version")) lines = lines.slice(1);
  const ranks = new Map<string, number>();
  for (let line of lines) {
    if (line.endsWith("\r")) line = line.slice(0, -1);
    if (line === "") continue;
    const space = line.indexOf(" ");
    const key = line.slice(0, space) + " " + line.slice(space + 1);
    if (!ranks.has(key)) ranks.set(key, ranks.size);
  }
  return ranks;
}

function bpeSymbols(symbols: string[], ranks: Map<string, number>): string[] {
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
    const merged: string[] = [];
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

function encodeGpt2(bytes: Uint8Array, vocabDir: string): number[] {
  const raw: Record<string, number> = JSON.parse(fs.readFileSync(path.join(vocabDir, "vocab.json"), "utf8"));
  const vocab = new Map<string, number>(Object.entries(raw));
  const ranks = loadGpt2Merges(path.join(vocabDir, "merges.txt"));
  const table = byteToUnicode();
  const cache = new Map<string, number[]>();
  const out: number[] = [];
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

function parseFlags(args: string[]): Record<string, string> {
  const flags: Record<string, string> = {};
  for (let i = 0; i < args.length; i += 2) {
    if (!args[i].startsWith("--") || i + 1 >= args.length) throw new Error(`Unexpected argument ${args[i]}`);
    flags[args[i]] = args[i + 1];
  }
  return flags;
}

const readBytes = (file: string): Uint8Array => new Uint8Array(fs.readFileSync(file));
const readJson = <T>(file: string): T => JSON.parse(fs.readFileSync(file, "utf8")) as T;
const emit = (value: unknown): void => {
  process.stdout.write(JSON.stringify(value) + "\n");
};

const [command, file, ...rest] = process.argv.slice(2);
if (!command || !file) {
  console.error("usage: your_program.sh <command> <file> [--flag value ...]");
  process.exit(1);
}
const flags = parseFlags(rest);

switch (command) {
  case "bytes":
    emit(Array.from(readBytes(file)));
    break;
  case "top-pair":
    emit(topPair(readJson<number[]>(file)));
    break;
  case "merge": {
    const [left, right] = flags["--pair"].split(",").map(Number);
    emit(merge(readJson<number[]>(file), [left, right], FIRST_MERGE_ID));
    break;
  }
  case "train":
    emit(train(readBytes(file), Number(flags["--num-merges"])));
    break;
  case "encode": {
    const bytes = readBytes(file);
    if (flags["--vocab"] !== undefined) emit(encodeGpt2(bytes, flags["--vocab"]));
    else emit(encode(bytes, readJson<Pair[]>(flags["--merges"]), flags["--pretokenize"] === "gpt2"));
    break;
  }
  case "decode":
    emit(decode(readJson<number[]>(file), readJson<Pair[]>(flags["--merges"])));
    break;
  default:
    console.error(`Unknown command ${command}`);
    process.exit(1);
}
