import type { Token, TokenType } from "./token.ts";
import type { Reporter } from "./reporter.ts";

const KEYWORDS: ReadonlyMap<string, TokenType> = new Map<string, TokenType>([
  ["and", "AND"], ["class", "CLASS"], ["else", "ELSE"], ["false", "FALSE"],
  ["for", "FOR"], ["fun", "FUN"], ["if", "IF"], ["nil", "NIL"],
  ["or", "OR"], ["print", "PRINT"], ["return", "RETURN"], ["super", "SUPER"],
  ["this", "THIS"], ["true", "TRUE"], ["var", "VAR"], ["while", "WHILE"],
]);

const SINGLE: ReadonlyMap<string, TokenType> = new Map<string, TokenType>([
  ["(", "LEFT_PAREN"], [")", "RIGHT_PAREN"], ["{", "LEFT_BRACE"], ["}", "RIGHT_BRACE"],
  [",", "COMMA"], [".", "DOT"], ["-", "MINUS"], ["+", "PLUS"], [";", "SEMICOLON"], ["*", "STAR"],
]);

function isDigit(c: string): boolean {
  return c >= "0" && c <= "9";
}

function isAlpha(c: string): boolean {
  return (c >= "a" && c <= "z") || (c >= "A" && c <= "Z") || c === "_";
}

/** Splits source text into tokens. Bad characters are reported and skipped, so scanning always reaches the end. */
export class Scanner {
  private readonly source: string;
  private readonly reporter: Reporter;
  private readonly tokens: Token[] = [];
  private start = 0;
  private current = 0;
  private line = 1;

  constructor(source: string, reporter: Reporter) {
    this.source = source;
    this.reporter = reporter;
  }

  scanTokens(): Token[] {
    while (!this.isAtEnd()) {
      this.start = this.current;
      this.scanToken();
    }
    this.tokens.push({ type: "EOF", lexeme: "", literal: null, line: this.line });
    return this.tokens;
  }

  private scanToken(): void {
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
          while (this.peek() !== "\n" && !this.isAtEnd()) {
            this.advance(); // a comment runs to the end of the line
          }
        } else {
          this.add("SLASH");
        }
        break;
      case " ": case "\r": case "\t": break;
      case "\n": this.line++; break;
      case "\"": this.string(); break;
      default:
        if (isDigit(c)) {
          this.number();
        } else if (isAlpha(c)) {
          this.identifier();
        } else {
          this.reporter.errorAtLine(this.line, "Unexpected character: " + c);
        }
    }
  }

  private string(): void {
    while (this.peek() !== "\"" && !this.isAtEnd()) {
      if (this.peek() === "\n") {
        this.line++; // strings may span lines
      }
      this.advance();
    }
    if (this.isAtEnd()) {
      this.reporter.errorAtLine(this.line, "Unterminated string.");
      return;
    }
    this.advance(); // the closing quote
    this.add("STRING", this.source.substring(this.start + 1, this.current - 1));
  }

  private number(): void {
    while (isDigit(this.peek())) {
      this.advance();
    }
    // A dot only belongs to the number if a digit follows it, so 123. is 123 then a DOT.
    if (this.peek() === "." && isDigit(this.peekNext())) {
      this.advance();
      while (isDigit(this.peek())) {
        this.advance();
      }
    }
    this.add("NUMBER", Number(this.source.substring(this.start, this.current)));
  }

  private identifier(): void {
    while (isAlpha(this.peek()) || isDigit(this.peek())) {
      this.advance();
    }
    this.add(KEYWORDS.get(this.source.substring(this.start, this.current)) ?? "IDENTIFIER");
  }

  private match(expected: string): boolean {
    if (this.isAtEnd() || this.source[this.current] !== expected) {
      return false;
    }
    this.current++;
    return true;
  }

  private peek(): string {
    return this.isAtEnd() ? "\0" : this.source[this.current];
  }

  private peekNext(): string {
    return this.current + 1 >= this.source.length ? "\0" : this.source[this.current + 1];
  }

  private advance(): string {
    return this.source[this.current++];
  }

  private isAtEnd(): boolean {
    return this.current >= this.source.length;
  }

  private add(type: TokenType, literal: number | string | null = null): void {
    this.tokens.push({ type, lexeme: this.source.substring(this.start, this.current), literal, line: this.line });
  }
}
