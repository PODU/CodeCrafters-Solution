import { Token, KEYWORDS } from "./token.js";

const SINGLE = new Map([
  ["(", "LEFT_PAREN"], [")", "RIGHT_PAREN"], ["{", "LEFT_BRACE"], ["}", "RIGHT_BRACE"],
  [",", "COMMA"], [".", "DOT"], ["-", "MINUS"], ["+", "PLUS"], [";", "SEMICOLON"], ["*", "STAR"],
]);

const isDigit = (c) => c >= "0" && c <= "9";
const isAlpha = (c) => (c >= "a" && c <= "z") || (c >= "A" && c <= "Z") || c === "_";

/** Splits source text into tokens. Bad characters are reported and skipped, so scanning always reaches the end. */
export class Scanner {
  constructor(source, reporter) {
    this.source = source;
    this.reporter = reporter;
    this.tokens = [];
    this.start = 0;
    this.current = 0;
    this.line = 1;
  }

  scanTokens() {
    while (!this.isAtEnd()) {
      this.start = this.current;
      this.scanToken();
    }
    this.tokens.push(new Token("EOF", "", null, this.line));
    return this.tokens;
  }

  scanToken() {
    const c = this.advance();
    const single = SINGLE.get(c);
    if (single !== undefined) {
      this.add(single);
      return;
    }
    switch (c) {
      case "!": this.add(this.match("=") ? "BANG_EQUAL" : "BANG"); break;
      case "=": this.add(this.match("=") ? "EQUAL_EQUAL" : "EQUAL"); break;
      case "<": this.add(this.match("=") ? "LESS_EQUAL" : "LESS"); break;
      case ">": this.add(this.match("=") ? "GREATER_EQUAL" : "GREATER"); break;
      case "/":
        if (this.match("/")) {
          while (this.peek() !== "\n" && !this.isAtEnd()) this.advance(); // a comment runs to the end of the line
        } else {
          this.add("SLASH");
        }
        break;
      case " ":
      case "\r":
      case "\t":
        break;
      case "\n":
        this.line++;
        break;
      case "\"":
        this.string();
        break;
      default:
        if (isDigit(c)) this.number();
        else if (isAlpha(c)) this.identifier();
        else this.reporter.error(this.line, "Unexpected character: " + c);
    }
  }

  string() {
    while (this.peek() !== "\"" && !this.isAtEnd()) {
      if (this.peek() === "\n") this.line++; // strings may span lines
      this.advance();
    }
    if (this.isAtEnd()) {
      this.reporter.error(this.line, "Unterminated string.");
      return;
    }
    this.advance(); // the closing quote
    this.add("STRING", this.source.substring(this.start + 1, this.current - 1));
  }

  number() {
    while (isDigit(this.peek())) this.advance();
    // A dot only belongs to the number if a digit follows it, so 123. is 123 then a DOT.
    if (this.peek() === "." && isDigit(this.peekNext())) {
      this.advance();
      while (isDigit(this.peek())) this.advance();
    }
    this.add("NUMBER", Number(this.source.substring(this.start, this.current)));
  }

  identifier() {
    while (isAlpha(this.peek()) || isDigit(this.peek())) this.advance();
    this.add(KEYWORDS.get(this.source.substring(this.start, this.current)) ?? "IDENTIFIER");
  }

  match(expected) {
    if (this.isAtEnd() || this.source[this.current] !== expected) return false;
    this.current++;
    return true;
  }

  peek() {
    return this.isAtEnd() ? "\0" : this.source[this.current];
  }

  peekNext() {
    return this.current + 1 >= this.source.length ? "\0" : this.source[this.current + 1];
  }

  advance() {
    return this.source[this.current++];
  }

  isAtEnd() {
    return this.current >= this.source.length;
  }

  add(type, literal = null) {
    this.tokens.push(new Token(type, this.source.substring(this.start, this.current), literal, this.line));
  }
}
