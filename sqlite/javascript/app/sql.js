import { equalsIgnoreCase, isWhitespace, parseDouble, parseLong } from "./values.js";

/**
 * A small hand-written SQL parser. It knows SELECT ... FROM ... WHERE ... LIMIT,
 * plus enough of CREATE TABLE and CREATE INDEX to read the schema.
 *
 * Expressions are plain objects:
 *   { kind: "column", name }
 *   { kind: "literal", value }  (null, BigInt, Number or string)
 *   { kind: "binary", operator, left, right }
 *   { kind: "countStar" }
 *   { kind: "star" }
 *
 * parseSelect returns { columns, table, where, limit }, where where and limit
 * (a BigInt) can be null. parseCreateIndex returns { name, table, columns, partial }:
 * partial means the index has a WHERE clause of its own, so it only covers some rows.
 */

export class SqlError extends Error {}

/**
 * The columns of a table, in the order they're stored, with their declared
 * types ("" if none). rowidAlias is the INTEGER PRIMARY KEY column, or -1.
 * That column is stored as NULL, because its real value is the rowid.
 */
export class CreateTable {
  constructor(name, columns, types, rowidAlias) {
    this.name = name;
    this.columns = columns;
    this.types = types;
    this.rowidAlias = rowidAlias;
  }

  /**
   * SQLite stores a whole-number REAL as an integer to save space, and
   * turns it back into a REAL when reading. A column has REAL affinity
   * when its type mentions REAL, FLOA or DOUB, and not INT.
   * https://www.sqlite.org/datatype3.html#determination_of_column_affinity
   */
  isReal(column) {
    const type = this.types[column].toUpperCase();
    if (["INT", "CHAR", "CLOB", "TEXT", "BLOB"].some((word) => type.includes(word))) {
      return false;
    }
    return ["REAL", "FLOA", "DOUB"].some((word) => type.includes(word));
  }
}

export function parseSelect(sql) {
  const parser = new Parser(sql);
  const select = parser.select();
  parser.finish();
  return select;
}

export function parseCreateTable(sql) {
  return new Parser(sql).createTable();
}

export function parseCreateIndex(sql) {
  return new Parser(sql).createIndex();
}

// WORD is a keyword or a bare name, QUOTED a name in "", `` or [] quotes.
const WORD = "word";
const QUOTED = "quoted";
const STRING = "string";
const NUMBER = "number";
const SYMBOL = "symbol";
const END = "end";

class Token {
  constructor(kind, text) {
    this.kind = kind;
    this.text = text;
  }

  is(keyword) {
    return (this.kind === WORD || this.kind === SYMBOL) && equalsIgnoreCase(this.text, keyword);
  }

  isName() {
    return this.kind === WORD || this.kind === QUOTED;
  }
}

// Java's Character.isDigit and isLetter take any script, not just ASCII.
const isDigit = (c) => /^\p{Nd}$/u.test(c);
const isLetter = (c) => /^\p{L}$/u.test(c);
const isLetterOrDigit = (c) => isLetter(c) || isDigit(c);

const TWO_CHARACTER_SYMBOLS = ["<=", ">=", "<>", "!=", "=="];

function tokenize(sql) {
  const tokens = [];
  let i = 0;
  while (i < sql.length) {
    const c = sql[i];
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
        const d = sql[i++];
        if (d === close) {
          // A doubled quote stands for one quote character.
          if (close !== "]" && i < sql.length && sql[i] === close) {
            text += close;
            i++;
            continue;
          }
          break;
        }
        text += d;
      }
      tokens.push(new Token(c === "'" ? STRING : QUOTED, text));
    } else if (isDigit(c) || (c === "." && i + 1 < sql.length && isDigit(sql[i + 1]))) {
      const start = i;
      while (i < sql.length && (isLetterOrDigit(sql[i]) || sql[i] === ".")) {
        i++;
      }
      tokens.push(new Token(NUMBER, sql.substring(start, i)));
    } else if (isLetter(c) || c === "_") {
      const start = i;
      while (i < sql.length && (isLetterOrDigit(sql[i]) || sql[i] === "_" || sql[i] === "$")) {
        i++;
      }
      tokens.push(new Token(WORD, sql.substring(start, i)));
    } else {
      const two = sql.substring(i, i + 2);
      if (TWO_CHARACTER_SYMBOLS.includes(two)) {
        tokens.push(new Token(SYMBOL, two));
        i += 2;
      } else {
        tokens.push(new Token(SYMBOL, c));
        i++;
      }
    }
  }
  tokens.push(new Token(END, ""));
  return tokens;
}

const COMPARISONS = ["=", "==", "!=", "<>", "<=", ">=", "<", ">"];

const COLUMN_CONSTRAINTS = [
  "CONSTRAINT", "PRIMARY", "NOT", "NULL", "UNIQUE", "CHECK", "DEFAULT",
  "COLLATE", "REFERENCES", "GENERATED", "AS",
];

class Parser {
  #tokens;
  #position = 0;

  constructor(sql) {
    this.#tokens = tokenize(sql);
  }

  select() {
    this.#expect("SELECT");
    const columns = [];
    do {
      columns.push(this.#resultColumn());
    } while (this.#accept(","));
    this.#expect("FROM");
    const table = this.#name();

    let where = null;
    if (this.#accept("WHERE")) {
      where = this.#expression();
    }
    let limit = null;
    if (this.#accept("LIMIT")) {
      limit = longOrThrow(this.#expectKind(NUMBER).text);
    }
    return { columns, table, where, limit };
  }

  #resultColumn() {
    if (this.#accept("*")) {
      return { kind: "star" };
    }
    if (this.#peek().is("COUNT") && this.#tokens[this.#position + 1].is("(")) {
      this.#position += 2;
      this.#expect("*");
      this.#expect(")");
      return { kind: "countStar" };
    }
    const column = this.#expression();
    if (this.#accept("AS")) {
      this.#name(); // aliases don't show up in the output, so there's nothing to keep
    }
    return column;
  }

  // Precedence, loosest first: OR, AND, comparisons.

  #expression() {
    let left = this.#and();
    while (this.#accept("OR")) {
      left = { kind: "binary", operator: "OR", left, right: this.#and() };
    }
    return left;
  }

  #and() {
    let left = this.#comparison();
    while (this.#accept("AND")) {
      left = { kind: "binary", operator: "AND", left, right: this.#comparison() };
    }
    return left;
  }

  #comparison() {
    const left = this.#primary();
    for (const operator of COMPARISONS) {
      if (this.#accept(operator)) {
        const normalized = { "==": "=", "<>": "!=" }[operator] ?? operator;
        return { kind: "binary", operator: normalized, left, right: this.#primary() };
      }
    }
    return left;
  }

  #primary() {
    const token = this.#peek();
    if (this.#accept("(")) {
      const inner = this.#expression();
      this.#expect(")");
      return inner;
    }
    if (this.#accept("-")) {
      return { kind: "literal", value: -number(this.#expectKind(NUMBER).text) };
    }
    if (token.kind === STRING) {
      this.#position++;
      return { kind: "literal", value: token.text };
    }
    if (token.kind === NUMBER) {
      this.#position++;
      return { kind: "literal", value: number(token.text) };
    }
    if (this.#accept("NULL")) {
      return { kind: "literal", value: null };
    }
    let column = this.#name();
    if (this.#accept(".")) {
      column = this.#name(); // table.column: there's only ever one table, so drop its name
    }
    return { kind: "column", name: column };
  }

  /**
   * CREATE TABLE name (column type constraints..., table constraints...)
   * Constraints are skipped, except to spot the INTEGER PRIMARY KEY.
   */
  createTable() {
    this.#expect("CREATE");
    if (!this.#accept("TEMP")) {
      this.#accept("TEMPORARY");
    }
    this.#expect("TABLE");
    this.#skipIfNotExists();
    const name = this.#qualifiedName();
    this.#expect("(");

    const columns = [];
    const types = [];
    let rowidAlias = -1;
    const integerColumns = [];
    do {
      const definition = this.#definitionTokens();
      const first = definition[0];
      if (["CONSTRAINT", "PRIMARY", "UNIQUE", "CHECK", "FOREIGN"].some((word) => first.is(word))) {
        // A table constraint. PRIMARY KEY (x) makes x the rowid, if x is an INTEGER column.
        if (first.is("PRIMARY") && definition.length === 5 && integerColumns.includes(definition[3].text)) {
          rowidAlias = columns.indexOf(definition[3].text);
        }
        continue;
      }
      columns.push(first.text);
      types.push(declaredType(definition));
      const integerType = definition.length > 1 && definition[1].is("INTEGER");
      if (integerType) {
        integerColumns.push(first.text);
      }
      for (let i = 1; i + 1 < definition.length; i++) {
        if (integerType && definition[i].is("PRIMARY") && definition[i + 1].is("KEY")
            && !(i + 2 < definition.length && definition[i + 2].is("DESC"))) {
          rowidAlias = columns.length - 1;
        }
      }
    } while (this.#accept(","));
    return new CreateTable(name, columns, types, rowidAlias);
  }

  /** The tokens of one column or constraint definition, up to the comma or bracket that ends it. */
  #definitionTokens() {
    const definition = [];
    let depth = 0;
    while (true) {
      const token = this.#peek();
      if (token.kind === END) {
        throw new SqlError("CREATE TABLE ended early");
      }
      if (depth === 0 && (token.is(",") || token.is(")"))) {
        if (definition.length === 0) {
          throw new SqlError("empty column definition");
        }
        return definition;
      }
      if (token.is("(")) {
        depth++;
      } else if (token.is(")")) {
        depth--;
      }
      definition.push(token);
      this.#position++;
    }
  }

  /** CREATE [UNIQUE] INDEX [IF NOT EXISTS] name ON table (column [COLLATE x] [ASC|DESC], ...) */
  createIndex() {
    this.#expect("CREATE");
    this.#accept("UNIQUE");
    this.#expect("INDEX");
    this.#skipIfNotExists();
    const name = this.#qualifiedName();
    this.#expect("ON");
    const table = this.#name();
    this.#expect("(");
    const columns = [];
    do {
      columns.push(this.#name());
      if (this.#accept("COLLATE")) {
        this.#name();
      }
      if (!this.#accept("ASC")) {
        this.#accept("DESC");
      }
    } while (this.#accept(","));
    this.#expect(")");
    return { name, table, columns, partial: this.#accept("WHERE") };
  }

  #skipIfNotExists() {
    if (this.#accept("IF")) {
      this.#expect("NOT");
      this.#expect("EXISTS");
    }
  }

  /** A name, possibly with a schema in front of it, as in main.apples. */
  #qualifiedName() {
    let name = this.#name();
    if (this.#accept(".")) {
      name = this.#name();
    }
    return name;
  }

  #peek() {
    return this.#tokens[this.#position];
  }

  #accept(text) {
    if (this.#peek().is(text)) {
      this.#position++;
      return true;
    }
    return false;
  }

  #expect(text) {
    if (!this.#accept(text)) {
      throw this.#error(`expected ${text.toUpperCase()}`);
    }
  }

  #expectKind(kind) {
    const token = this.#peek();
    if (token.kind !== kind) {
      throw this.#error(`expected a ${kind}`);
    }
    this.#position++;
    return token;
  }

  #name() {
    const token = this.#peek();
    if (!token.isName() && token.kind !== STRING) {
      throw this.#error("expected a name");
    }
    this.#position++;
    return token.text;
  }

  finish() {
    this.#accept(";");
    if (this.#peek().kind !== END) {
      throw this.#error("unexpected text");
    }
  }

  #error(message) {
    const token = this.#peek();
    const near = token.kind === END ? "the end" : `"${token.text}"`;
    return new SqlError(`${message} near ${near}`);
  }
}

/** The words after a column's name and before its first constraint, like "VARCHAR ( 20 )". */
function declaredType(definition) {
  const words = [];
  for (const token of definition.slice(1)) {
    if (COLUMN_CONSTRAINTS.some((word) => token.is(word))) {
      break;
    }
    words.push(token.text);
  }
  return words.join(" ");
}

/** A whole number becomes a BigInt, anything else a Number. Negating either works with the - operator. */
function number(text) {
  const whole = parseLong(text);
  if (whole !== null) {
    return whole;
  }
  const real = parseDouble(text);
  if (real === null) {
    throw new SqlError(`For input string: "${text}"`); // the message Java's NumberFormatException gives
  }
  return real;
}

function longOrThrow(text) {
  const value = parseLong(text);
  if (value === null) {
    throw new SqlError(`For input string: "${text}"`);
  }
  return value;
}
