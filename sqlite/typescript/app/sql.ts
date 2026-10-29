import { parseDouble, parseLong, type Value } from "./values.ts";

// SELECT ... FROM ... WHERE ... LIMIT, plus enough CREATE TABLE / CREATE INDEX
// to read the schema.

export type Expr =
  | { kind: "column"; name: string }
  | { kind: "literal"; value: Value }
  | { kind: "binary"; operator: string; left: Expr; right: Expr }
  | { kind: "countStar" }
  | { kind: "star" };

export interface Select {
  columns: Expr[];
  table: string;
  where: Expr | null;
  limit: bigint | null;
}

// types[i] is "" when undeclared. rowidAlias is the INTEGER PRIMARY KEY column index, or -1.
export class CreateTable {
  readonly name: string;
  readonly columns: string[];
  readonly types: string[];
  readonly rowidAlias: number;

  constructor(name: string, columns: string[], types: string[], rowidAlias: number) {
    this.name = name;
    this.columns = columns;
    this.types = types;
    this.rowidAlias = rowidAlias;
  }

  /**
   * SQLite may store whole-number REALs as integers, so REAL-affinity columns
   * need converting back on read.
   * https://www.sqlite.org/datatype3.html#determination_of_column_affinity
   */
  isReal(column: number): boolean {
    const type = this.types[column]!.toUpperCase();
    if (["INT", "CHAR", "CLOB", "TEXT", "BLOB"].some((word) => type.includes(word))) {
      return false;
    }
    return ["REAL", "FLOA", "DOUB"].some((word) => type.includes(word));
  }
}

export interface CreateIndex {
  name: string;
  table: string;
  columns: string[];
  partial: boolean; // has its own WHERE, so doesn't cover every row
}

export class SqlError extends Error {}

export function parseSelect(sql: string): Select {
  const parser = new Parser(sql);
  const select = parser.select();
  parser.finish();
  return select;
}

export function parseCreateTable(sql: string): CreateTable {
  return new Parser(sql).createTable();
}

export function parseCreateIndex(sql: string): CreateIndex {
  return new Parser(sql).createIndex();
}

export function equalsIgnoreCase(a: string, b: string): boolean {
  return a.length === b.length && a.toLowerCase() === b.toLowerCase();
}

// "word" is a keyword or bare identifier; "quoted" is an identifier in "", `` or [].
type Kind = "word" | "quoted" | "string" | "number" | "symbol" | "end";

interface Token {
  kind: Kind;
  text: string;
}

function is(token: Token, keyword: string): boolean {
  return (token.kind === "word" || token.kind === "symbol") && equalsIgnoreCase(token.text, keyword);
}

function isName(token: Token): boolean {
  return token.kind === "word" || token.kind === "quoted";
}

const isWhitespace = (c: string): boolean => /\s/.test(c);
const isDigit = (c: string): boolean => /\p{Nd}/u.test(c);
const isLetter = (c: string): boolean => /\p{L}/u.test(c);
const isLetterOrDigit = (c: string): boolean => isLetter(c) || isDigit(c);

function tokenize(sql: string): Token[] {
  const tokens: Token[] = [];
  let i = 0;
  while (i < sql.length) {
    const c = sql[i]!;
    if (isWhitespace(c)) {
      i++;
    } else if (sql.startsWith("--", i)) {
      const end = sql.indexOf("\n", i);
      i = end < 0 ? sql.length : end;
    } else if (c === "'" || c === '"' || c === "`" || c === "[") {
      const close = c === "[" ? "]" : c;
      let text = "";
      i++;
      while (true) {
        if (i >= sql.length) {
          throw new SqlError(`unterminated ${c} in: ${sql}`);
        }
        const d = sql[i++]!;
        if (d === close) {
          // doubled quote = literal quote
          if (close !== "]" && i < sql.length && sql[i] === close) {
            text += close;
            i++;
            continue;
          }
          break;
        }
        text += d;
      }
      tokens.push({ kind: c === "'" ? "string" : "quoted", text });
    } else if (isDigit(c) || (c === "." && i + 1 < sql.length && isDigit(sql[i + 1]!))) {
      const start = i;
      while (i < sql.length && (isLetterOrDigit(sql[i]!) || sql[i] === ".")) {
        i++;
      }
      tokens.push({ kind: "number", text: sql.substring(start, i) });
    } else if (isLetter(c) || c === "_") {
      const start = i;
      while (i < sql.length && (isLetterOrDigit(sql[i]!) || sql[i] === "_" || sql[i] === "$")) {
        i++;
      }
      tokens.push({ kind: "word", text: sql.substring(start, i) });
    } else {
      const two = sql.substring(i, i + 2);
      if (["<=", ">=", "<>", "!=", "=="].includes(two)) {
        tokens.push({ kind: "symbol", text: two });
        i += 2;
      } else {
        tokens.push({ kind: "symbol", text: c });
        i++;
      }
    }
  }
  tokens.push({ kind: "end", text: "" });
  return tokens;
}

const COMPARISONS = ["=", "==", "!=", "<>", "<=", ">=", "<", ">"];

const COLUMN_CONSTRAINTS = [
  "CONSTRAINT", "PRIMARY", "NOT", "NULL", "UNIQUE", "CHECK", "DEFAULT",
  "COLLATE", "REFERENCES", "GENERATED", "AS",
];

class Parser {
  private readonly tokens: Token[];
  private position = 0;

  constructor(sql: string) {
    this.tokens = tokenize(sql);
  }

  select(): Select {
    this.expect("SELECT");
    const columns: Expr[] = [];
    do {
      columns.push(this.resultColumn());
    } while (this.accept(","));
    this.expect("FROM");
    const table = this.name();

    let where: Expr | null = null;
    if (this.accept("WHERE")) {
      where = this.expression();
    }
    let limit: bigint | null = null;
    if (this.accept("LIMIT")) {
      const text = this.expectKind("number").text;
      limit = parseLong(text);
      if (limit === null) {
        throw notANumber(text);
      }
    }
    return { columns, table, where, limit };
  }

  private resultColumn(): Expr {
    if (this.accept("*")) {
      return { kind: "star" };
    }
    if (is(this.peek(), "COUNT") && is(this.tokens[this.position + 1]!, "(")) {
      this.position += 2;
      this.expect("*");
      this.expect(")");
      return { kind: "countStar" };
    }
    const column = this.expression();
    if (this.accept("AS")) {
      this.name(); // aliases never appear in output
    }
    return column;
  }

  // OR < AND < comparisons
  private expression(): Expr {
    let left = this.and();
    while (this.accept("OR")) {
      left = { kind: "binary", operator: "OR", left, right: this.and() };
    }
    return left;
  }

  private and(): Expr {
    let left = this.comparison();
    while (this.accept("AND")) {
      left = { kind: "binary", operator: "AND", left, right: this.comparison() };
    }
    return left;
  }

  private comparison(): Expr {
    const left = this.primary();
    for (const operator of COMPARISONS) {
      if (this.accept(operator)) {
        const normalized = operator === "==" ? "=" : operator === "<>" ? "!=" : operator;
        return { kind: "binary", operator: normalized, left, right: this.primary() };
      }
    }
    return left;
  }

  private primary(): Expr {
    const token = this.peek();
    if (this.accept("(")) {
      const inner = this.expression();
      this.expect(")");
      return inner;
    }
    if (this.accept("-")) {
      return { kind: "literal", value: negate(number(this.expectKind("number").text)) };
    }
    if (token.kind === "string") {
      this.position++;
      return { kind: "literal", value: token.text };
    }
    if (token.kind === "number") {
      this.position++;
      return { kind: "literal", value: number(token.text) };
    }
    if (this.accept("NULL")) {
      return { kind: "literal", value: null };
    }
    let column = this.name();
    if (this.accept(".")) {
      column = this.name(); // table.column; single-table queries, so drop the table
    }
    return { kind: "column", name: column };
  }

  // Constraints are skipped except for spotting the INTEGER PRIMARY KEY.
  createTable(): CreateTable {
    this.expect("CREATE");
    if (!this.accept("TEMP")) {
      this.accept("TEMPORARY");
    }
    this.expect("TABLE");
    this.skipIfNotExists();
    const name = this.qualifiedName();
    this.expect("(");

    const columns: string[] = [];
    const types: string[] = [];
    let rowidAlias = -1;
    const integerColumns: string[] = [];
    do {
      const definition = this.definitionTokens();
      const first = definition[0]!;
      if (["CONSTRAINT", "PRIMARY", "UNIQUE", "CHECK", "FOREIGN"].some((word) => is(first, word))) {
        // Table constraint. PRIMARY KEY (x) on an INTEGER column makes x the rowid alias.
        if (is(first, "PRIMARY") && definition.length === 5 && integerColumns.includes(definition[3]!.text)) {
          rowidAlias = columns.indexOf(definition[3]!.text);
        }
        continue;
      }
      columns.push(first.text);
      types.push(declaredType(definition));
      const integerType = definition.length > 1 && is(definition[1]!, "INTEGER");
      if (integerType) {
        integerColumns.push(first.text);
      }
      for (let i = 1; i + 1 < definition.length; i++) {
        if (integerType && is(definition[i]!, "PRIMARY") && is(definition[i + 1]!, "KEY")
            && !(i + 2 < definition.length && is(definition[i + 2]!, "DESC"))) {
          rowidAlias = columns.length - 1;
        }
      }
    } while (this.accept(","));
    return new CreateTable(name, columns, types, rowidAlias);
  }

  private definitionTokens(): Token[] {
    const definition: Token[] = [];
    let depth = 0;
    while (true) {
      const token = this.peek();
      if (token.kind === "end") {
        throw new SqlError("CREATE TABLE ended early");
      }
      if (depth === 0 && (is(token, ",") || is(token, ")"))) {
        if (definition.length === 0) {
          throw new SqlError("empty column definition");
        }
        return definition;
      }
      if (is(token, "(")) {
        depth++;
      } else if (is(token, ")")) {
        depth--;
      }
      definition.push(token);
      this.position++;
    }
  }

  // CREATE [UNIQUE] INDEX [IF NOT EXISTS] name ON table (column [COLLATE x] [ASC|DESC], ...)
  createIndex(): CreateIndex {
    this.expect("CREATE");
    this.accept("UNIQUE");
    this.expect("INDEX");
    this.skipIfNotExists();
    const name = this.qualifiedName();
    this.expect("ON");
    const table = this.name();
    this.expect("(");
    const columns: string[] = [];
    do {
      columns.push(this.name());
      if (this.accept("COLLATE")) {
        this.name();
      }
      if (!this.accept("ASC")) {
        this.accept("DESC");
      }
    } while (this.accept(","));
    this.expect(")");
    return { name, table, columns, partial: this.accept("WHERE") };
  }

  private skipIfNotExists(): void {
    if (this.accept("IF")) {
      this.expect("NOT");
      this.expect("EXISTS");
    }
  }

  // main.apples -> apples
  private qualifiedName(): string {
    let name = this.name();
    if (this.accept(".")) {
      name = this.name();
    }
    return name;
  }

  private peek(): Token {
    return this.tokens[this.position]!;
  }

  private accept(text: string): boolean {
    if (is(this.peek(), text)) {
      this.position++;
      return true;
    }
    return false;
  }

  private expect(text: string): void {
    if (!this.accept(text)) {
      throw this.error(`expected ${text.toUpperCase()}`);
    }
  }

  private expectKind(kind: Kind): Token {
    const token = this.peek();
    if (token.kind !== kind) {
      throw this.error(`expected a ${kind}`);
    }
    this.position++;
    return token;
  }

  private name(): string {
    const token = this.peek();
    if (!isName(token) && token.kind !== "string") {
      throw this.error("expected a name");
    }
    this.position++;
    return token.text;
  }

  finish(): void {
    this.accept(";");
    if (this.peek().kind !== "end") {
      throw this.error("unexpected text");
    }
  }

  private error(message: string): SqlError {
    const token = this.peek();
    const near = token.kind === "end" ? "the end" : `"${token.text}"`;
    return new SqlError(`${message} near ${near}`);
  }
}

// Tokens between the column name and its first constraint, e.g. "VARCHAR ( 20 )".
function declaredType(definition: Token[]): string {
  const words: string[] = [];
  for (const token of definition.slice(1)) {
    if (COLUMN_CONSTRAINTS.some((word) => is(token, word))) {
      break;
    }
    words.push(token.text);
  }
  return words.join(" ");
}

function number(text: string): bigint | number {
  const value = parseLong(text) ?? parseDouble(text);
  if (value === null) {
    throw notANumber(text);
  }
  return value;
}

// Matches Java's NumberFormatException message.
function notANumber(text: string): SqlError {
  return new SqlError(`For input string: "${text}"`);
}

// Wraps like a Java long: -(-2^63) == -2^63.
function negate(value: bigint | number): bigint | number {
  return typeof value === "bigint" ? BigInt.asIntN(64, -value) : -value;
}
