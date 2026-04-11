/**
 * A small backtracking regex engine. It understands literals, ., \d \w \s
 * (and \D \W \S), [classes], ^ and $, groups with |, the quantifiers
 * * + ? {n} {n,} {n,m}, and backreferences \1 to \9.
 *
 * Matching is continuation-passing: each node matches its piece of the text
 * and then calls `next` with the position it stopped at, to match whatever
 * comes after it. If that fails, the node tries its next option. Greedy
 * quantifiers, alternation and backreferences all fall out of that one idea.
 *
 * Text is an array of Unicode code points, so `.` never splits a character.
 */

export class PatternError extends Error {}

type Continuation = (position: number) => boolean;

/** One matching attempt: the text, plus where each group's capture starts and ends. */
interface Attempt {
  text: number[];
  starts: number[];
  ends: number[];
}

type CharPredicate = (c: number) => boolean;
/** A node that matches exactly one character carries its test, so repeat can loop over it. */
type Node = ((attempt: Attempt, position: number, next: Continuation) => boolean) & {
  accepts?: CharPredicate;
};

const charTest = (accepts: CharPredicate): Node =>
  Object.assign(
    (a: Attempt, pos: number, next: Continuation) =>
      pos < a.text.length && accepts(a.text[pos]) && next(pos + 1),
    { accepts },
  );

const startOfLine: Node = (_a, pos, next) => pos === 0 && next(pos);

const endOfLine: Node = (a, pos, next) => pos === a.text.length && next(pos);

const sequence = (parts: Node[]): Node => (a, pos, next) => {
  const from = (i: number, p: number): boolean =>
    i === parts.length ? next(p) : parts[i](a, p, (after) => from(i + 1, after));
  return from(0, pos);
};

const alternation = (options: Node[]): Node => (a, pos, next) =>
  options.some((option) => option(a, pos, next));

/** A (...) group, which remembers what it matched for backreferences. */
const group = (n: number, body: Node): Node => (a, pos, next) => {
  const prevStart = a.starts[n];
  const prevEnd = a.ends[n];
  return body(a, pos, (after) => {
    a.starts[n] = pos;
    a.ends[n] = after;
    if (next(after)) return true;
    // This path failed, so what it captured mustn't leak into the next one tried.
    a.starts[n] = prevStart;
    a.ends[n] = prevEnd;
    return false;
  });
};

/** \1, \2 and so on: the exact text a group matched earlier. */
const backreference = (n: number): Node => (a, pos, next) => {
  const start = a.starts[n];
  if (start < 0) return false; // the group hasn't matched anything yet
  const length = a.ends[n] - start;
  if (pos + length > a.text.length) return false;
  for (let i = 0; i < length; i++) {
    if (a.text[pos + i] !== a.text[start + i]) return false;
  }
  return next(pos + length);
};

/** body{min,max}, greedy: take as many as possible, then give them back one at a time. */
const repeat = (body: Node, min: number, max: number): Node => {
  const accepts = body.accepts;
  if (accepts !== undefined) {
    // One character at a time, as in .* or \d+: count how far it can go in a loop
    // instead of recursing once per character, so long lines don't run out of stack.
    return (a, pos, next) => {
      let n = 0;
      while (n < max && pos + n < a.text.length && accepts(a.text[pos + n])) n++;
      for (; n >= min; n--) {
        if (next(pos + n)) return true;
      }
      return false;
    };
  }
  return repeatAny(body, min, max);
};

const repeatAny = (body: Node, min: number, max: number): Node => (a, pos, next) => {
  const count = (n: number, p: number): boolean =>
    (n < max &&
      body(a, p, (after) =>
        // A repetition that matched nothing would loop forever, so it only
        // counts while we still owe the minimum.
        (after !== p || n < min) && count(n + 1, after),
      )) ||
    (n >= min && next(p));
  return count(0, pos);
};

// Character classes are ASCII only, like grep in the C locale.

const code = (s: string): number => s.codePointAt(0)!;
const isDigit: CharPredicate = (c) => c >= 0x30 && c <= 0x39;
const isWord: CharPredicate = (c) =>
  c === 0x5f || isDigit(c) || (c >= 0x61 && c <= 0x7a) || (c >= 0x41 && c <= 0x5a);
const isSpace: CharPredicate = (c) => c === 0x20 || (c >= 0x09 && c <= 0x0d);

/** The letter after a backslash. Anything that isn't a shorthand stands for itself, so \b is a b. */
function shorthandOrLiteral(c: number): CharPredicate {
  switch (String.fromCodePoint(c)) {
    case "d": return isDigit;
    case "D": return (x) => !isDigit(x);
    case "w": return isWord;
    case "W": return (x) => !isWord(x);
    case "s": return isSpace;
    case "S": return (x) => !isSpace(x);
    default: return (x) => x === c;
  }
}

class Parser {
  readonly pattern: number[];
  pos = 0;
  groupCount = 0;

  constructor(pattern: string) {
    this.pattern = Array.from(pattern, code);
  }

  private peek(): number {
    return this.pos < this.pattern.length ? this.pattern[this.pos] : -1;
  }

  /** a|b|c, up to a closing ) or the end of the pattern. */
  parseAlternation(): Node {
    const options = [this.parseSequence()];
    while (this.peek() === code("|")) {
      this.pos++;
      options.push(this.parseSequence());
    }
    return options.length === 1 ? options[0] : alternation(options);
  }

  private parseSequence(): Node {
    const parts: Node[] = [];
    while (this.pos < this.pattern.length && this.peek() !== code("|") && this.peek() !== code(")")) {
      parts.push(this.parseQuantifiers(this.parseAtom()));
    }
    return parts.length === 1 ? parts[0] : sequence(parts);
  }

  private parseQuantifiers(atom: Node): Node {
    while (this.pos < this.pattern.length) {
      const c = this.peek();
      if (c === code("*")) {
        atom = repeat(atom, 0, Infinity);
      } else if (c === code("+")) {
        atom = repeat(atom, 1, Infinity);
      } else if (c === code("?")) {
        atom = repeat(atom, 0, 1);
      } else if (c === code("{")) {
        const bounds = this.parseBraces();
        if (bounds === null) return atom; // not a real quantifier, so the { stays an ordinary character
        atom = repeat(atom, bounds[0], bounds[1]);
        continue;
      } else {
        return atom;
      }
      this.pos++;
    }
    return atom;
  }

  /** {n}, {n,} or {n,m}. Leaves the position alone and returns null if it's none of those. */
  private parseBraces(): [number, number] | null {
    const p = this.pattern;
    let cursor = this.pos + 1;
    const number = (): number | null => {
      const start = cursor;
      let n = 0;
      while (cursor < p.length && isDigit(p[cursor])) n = n * 10 + (p[cursor++] - 0x30);
      return cursor > start ? n : null;
    };

    const min = number();
    if (min === null) return null;
    let max = min;
    if (cursor < p.length && p[cursor] === code(",")) {
      cursor++;
      max = number() ?? Infinity; // {n,} has no upper limit
    }
    if (cursor >= p.length || p[cursor] !== code("}")) return null;
    if (max < min) throw new PatternError("Invalid content of \\{\\}");
    this.pos = cursor + 1;
    return [min, max];
  }

  private parseAtom(): Node {
    const c = this.pattern[this.pos++];
    switch (String.fromCodePoint(c)) {
      case "(": {
        const n = ++this.groupCount; // numbered by where the ( is, so outer groups come first
        const body = this.parseAlternation();
        if (this.peek() !== code(")")) throw new PatternError("Unmatched ( or \\(");
        this.pos++;
        return group(n, body);
      }
      case "[":
        return this.parseClass();
      case ".":
        return charTest((x) => x !== 0x0a);
      case "^":
        return startOfLine;
      case "$":
        return endOfLine;
      case "\\": {
        if (this.pos >= this.pattern.length) throw new PatternError("Trailing backslash");
        const escaped = this.pattern[this.pos++];
        if (escaped >= code("1") && escaped <= code("9")) return backreference(escaped - 0x30);
        return charTest(shorthandOrLiteral(escaped));
      }
      default:
        return charTest((x) => x === c);
    }
  }

  /** [abc], [^abc], [a-z0-9_], and \d or \w inside the brackets. */
  private parseClass(): Node {
    const p = this.pattern;
    const negated = this.peek() === code("^");
    if (negated) this.pos++;

    const members: CharPredicate[] = [];
    let first = true;
    for (;;) {
      if (this.pos >= p.length) throw new PatternError("Unmatched [, [^, [:, [., or [=");
      const c = p[this.pos++];
      if (c === code("]") && !first) break; // a ] straight after [ or [^ is just a character
      first = false;

      if (c === code("\\") && this.pos < p.length) {
        members.push(shorthandOrLiteral(p[this.pos++]));
      } else if (this.peek() === code("-") && this.pos + 1 < p.length && p[this.pos + 1] !== code("]")) {
        const to = p[this.pos + 1];
        this.pos += 2;
        members.push((x) => x >= c && x <= to);
      } else {
        members.push((x) => x === c);
      }
    }
    return charTest((x) => members.some((member) => member(x)) !== negated);
  }
}

export class Regex {
  private readonly root: Node;
  private readonly groupCount: number;

  constructor(pattern: string) {
    const parser = new Parser(pattern);
    this.root = parser.parseAlternation();
    if (parser.pos < parser.pattern.length) throw new PatternError("Unmatched ) or \\)");
    this.groupCount = parser.groupCount;
  }

  /**
   * The leftmost match starting at or after `from`, as [start, end], or null.
   * Among matches starting at the same place, the first one the pattern
   * reaches wins, so quantifiers are greedy and alternatives go left to right.
   */
  find(text: number[], from = 0): [number, number] | null {
    for (let start = from; start <= text.length; start++) {
      const attempt: Attempt = {
        text,
        starts: new Array<number>(this.groupCount + 1).fill(-1),
        ends: new Array<number>(this.groupCount + 1).fill(-1),
      };
      let end = -1;
      if (this.root(attempt, start, (pos) => { end = pos; return true; })) return [start, end];
    }
    return null;
  }
}
