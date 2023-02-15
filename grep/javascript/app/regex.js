/**
 * A small backtracking regex engine. It understands literals, ., \d \w \s
 * (and \D \W \S), [classes], ^ and $, groups with |, the quantifiers
 * * + ? {n} {n,} {n,m}, and backreferences \1 to \9.
 *
 * Matching is continuation-passing: each node is a function
 * (attempt, position, next) that matches its piece of the text and then calls
 * next(positionAfterIt) to match whatever comes next. If that fails, the node
 * tries its next option. Greedy quantifiers, alternation and backreferences
 * all fall out of that one idea.
 *
 * Text is an array of Unicode code points, so `.` never splits a character.
 * An attempt is { text, starts, ends }: the text plus each group's capture.
 */

class PatternError extends Error {}

/** Anything that consumes exactly one character. */
const charTest = (accepts) => (a, pos, next) =>
  pos < a.text.length && accepts(a.text[pos]) && next(pos + 1);

const startOfLine = (_a, pos, next) => pos === 0 && next(pos);

const endOfLine = (a, pos, next) => pos === a.text.length && next(pos);

const sequence = (parts) => (a, pos, next) => {
  const from = (i, p) =>
    i === parts.length ? next(p) : parts[i](a, p, (after) => from(i + 1, after));
  return from(0, pos);
};

const alternation = (options) => (a, pos, next) =>
  options.some((option) => option(a, pos, next));

/** A (...) group, which remembers what it matched for backreferences. */
const group = (n, body) => (a, pos, next) => {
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
const backreference = (n) => (a, pos, next) => {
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
const repeat = (body, min, max) => (a, pos, next) => {
  const count = (n, p) =>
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

const code = (s) => s.codePointAt(0);
const isDigit = (c) => c >= 0x30 && c <= 0x39;
const isWord = (c) =>
  c === 0x5f || isDigit(c) || (c >= 0x61 && c <= 0x7a) || (c >= 0x41 && c <= 0x5a);
const isSpace = (c) => c === 0x20 || (c >= 0x09 && c <= 0x0d);

/** The letter after a backslash. Anything that isn't a shorthand stands for itself, so \b is a b. */
function shorthandOrLiteral(c) {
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
  constructor(pattern) {
    this.pattern = Array.from(pattern, code);
    this.pos = 0;
    this.groupCount = 0;
  }

  peek() {
    return this.pos < this.pattern.length ? this.pattern[this.pos] : -1;
  }

  /** a|b|c, up to a closing ) or the end of the pattern. */
  parseAlternation() {
    const options = [this.parseSequence()];
    while (this.peek() === code("|")) {
      this.pos++;
      options.push(this.parseSequence());
    }
    return options.length === 1 ? options[0] : alternation(options);
  }

  parseSequence() {
    const parts = [];
    while (this.pos < this.pattern.length && this.peek() !== code("|") && this.peek() !== code(")")) {
      parts.push(this.parseQuantifiers(this.parseAtom()));
    }
    return parts.length === 1 ? parts[0] : sequence(parts);
  }

  parseQuantifiers(atom) {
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
  parseBraces() {
    const p = this.pattern;
    let cursor = this.pos + 1;
    const number = () => {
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

  parseAtom() {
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
  parseClass() {
    const p = this.pattern;
    const negated = this.peek() === code("^");
    if (negated) this.pos++;

    const members = [];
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

class Regex {
  constructor(pattern) {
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
  find(text, from = 0) {
    for (let start = from; start <= text.length; start++) {
      const attempt = {
        text,
        starts: new Array(this.groupCount + 1).fill(-1),
        ends: new Array(this.groupCount + 1).fill(-1),
      };
      let end = -1;
      if (this.root(attempt, start, (pos) => { end = pos; return true; })) return [start, end];
    }
    return null;
  }
}

module.exports = { Regex, PatternError };
