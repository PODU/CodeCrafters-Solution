// A strict RFC 8259 JSON parser that keeps every object member in order.
//
// JSON.parse silently keeps only the last value of a repeated key, which the
// firewall must detect (request bodies, virtual patches) or still inspect
// (response leaks). It also turns 90.0 into an integer; the raw number text is
// kept here so the detector score can be validated exactly.

export type JsonNode =
  | { kind: "object"; keys: string[]; values: JsonNode[]; duplicates: boolean }
  | { kind: "array"; items: JsonNode[]; duplicates: boolean }
  | { kind: "string"; value: string }
  | { kind: "number"; text: string }
  | { kind: "literal"; value: boolean | null };

export class JsonError extends Error {}

export function parseJson(text: string): JsonNode {
  const parser = new Parser(text);
  parser.skipWhitespace();
  const value = parser.value(0);
  parser.skipWhitespace();
  if (parser.pos !== text.length) throw new JsonError("trailing data");
  return value;
}

/** Like parseJson, but duplicate keys at any depth are an error. */
export function parseStrictJson(text: string): JsonNode {
  const value = parseJson(text);
  if ((value.kind === "object" || value.kind === "array") && value.duplicates) {
    throw new JsonError("duplicate key");
  }
  return value;
}

/** Decoded strings at every depth, optionally including object keys. */
export function jsonStrings(node: JsonNode, withKeys: boolean): string[] {
  const out: string[] = [];
  const walk = (current: JsonNode): void => {
    switch (current.kind) {
      case "string":
        out.push(current.value);
        break;
      case "object":
        current.keys.forEach((key, index) => {
          if (withKeys) out.push(key);
          walk(current.values[index]);
        });
        break;
      case "array":
        current.items.forEach(walk);
        break;
    }
  };
  walk(node);
  return out;
}

const NUMBER = /-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?/y;
const MAX_DEPTH = 512;

class Parser {
  text: string;
  pos = 0;

  constructor(text: string) {
    this.text = text;
  }

  skipWhitespace(): void {
    while (this.pos < this.text.length) {
      const c = this.text[this.pos];
      if (c !== " " && c !== "\t" && c !== "\n" && c !== "\r") break;
      this.pos++;
    }
  }

  value(depth: number): JsonNode {
    if (depth > MAX_DEPTH) throw new JsonError("nesting too deep");
    const c = this.text[this.pos];
    if (c === "{") return this.object(depth);
    if (c === "[") return this.array(depth);
    if (c === '"') return { kind: "string", value: this.string() };
    for (const [word, value] of [["true", true], ["false", false], ["null", null]] as const) {
      if (this.text.startsWith(word, this.pos)) {
        this.pos += word.length;
        return { kind: "literal", value };
      }
    }
    NUMBER.lastIndex = this.pos;
    const match = NUMBER.exec(this.text);
    if (match && match[0].length > 0) {
      this.pos += match[0].length;
      return { kind: "number", text: match[0] };
    }
    throw new JsonError(`unexpected input at ${this.pos}`);
  }

  object(depth: number): JsonNode {
    this.pos++; // {
    const keys: string[] = [];
    const values: JsonNode[] = [];
    const seen = new Set<string>();
    let duplicates = false;
    this.skipWhitespace();
    if (this.text[this.pos] === "}") {
      this.pos++;
      return { kind: "object", keys, values, duplicates };
    }
    for (;;) {
      this.skipWhitespace();
      if (this.text[this.pos] !== '"') throw new JsonError("expected key");
      const key = this.string();
      if (seen.has(key)) duplicates = true;
      seen.add(key);
      this.skipWhitespace();
      if (this.text[this.pos++] !== ":") throw new JsonError("expected ':'");
      this.skipWhitespace();
      const member = this.value(depth + 1);
      if ((member.kind === "object" || member.kind === "array") && member.duplicates) duplicates = true;
      keys.push(key);
      values.push(member);
      this.skipWhitespace();
      const next = this.text[this.pos++];
      if (next === "}") return { kind: "object", keys, values, duplicates };
      if (next !== ",") throw new JsonError("expected ',' or '}'");
    }
  }

  array(depth: number): JsonNode {
    this.pos++; // [
    const items: JsonNode[] = [];
    let duplicates = false;
    this.skipWhitespace();
    if (this.text[this.pos] === "]") {
      this.pos++;
      return { kind: "array", items, duplicates };
    }
    for (;;) {
      this.skipWhitespace();
      const item = this.value(depth + 1);
      if ((item.kind === "object" || item.kind === "array") && item.duplicates) duplicates = true;
      items.push(item);
      this.skipWhitespace();
      const next = this.text[this.pos++];
      if (next === "]") return { kind: "array", items, duplicates };
      if (next !== ",") throw new JsonError("expected ',' or ']'");
    }
  }

  string(): string {
    this.pos++; // opening quote
    let out = "";
    for (;;) {
      if (this.pos >= this.text.length) throw new JsonError("unterminated string");
      const c = this.text[this.pos++];
      if (c === '"') return out;
      if (c < " ") throw new JsonError("control character in string");
      if (c !== "\\") {
        out += c;
        continue;
      }
      const escape = this.text[this.pos++];
      switch (escape) {
        case '"':
        case "\\":
        case "/":
          out += escape;
          break;
        case "b":
          out += "\b";
          break;
        case "f":
          out += "\f";
          break;
        case "n":
          out += "\n";
          break;
        case "r":
          out += "\r";
          break;
        case "t":
          out += "\t";
          break;
        case "u": {
          const hex = this.text.slice(this.pos, this.pos + 4);
          if (!/^[0-9a-fA-F]{4}$/.test(hex)) throw new JsonError("invalid \\u escape");
          this.pos += 4;
          out += String.fromCharCode(parseInt(hex, 16)); // surrogate pairs recombine
          break;
        }
        default:
          throw new JsonError("invalid escape");
      }
    }
  }
}
