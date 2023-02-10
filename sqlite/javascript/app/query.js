import { BTree } from "./btree.js";
import { decode } from "./records.js";
import { parseCreateIndex, parseCreateTable, SqlError } from "./sql.js";
import { compareLoosely, equalsIgnoreCase, format, parseDouble, strip } from "./values.js";

/** Thrown for mistakes in the query itself, like a table that doesn't exist. */
export class QueryError extends Error {}

/** Runs a SELECT against one table, using an index when the WHERE clause allows it. */
export class Query {
  #database;
  #btree;

  constructor(database) {
    this.#database = database;
    this.#btree = new BTree(database);
  }

  run(select) {
    const schema = this.#database.schema();
    const table = schema.find((entry) => entry.type === "table" && equalsIgnoreCase(entry.tableName, select.table));
    if (!table) {
      throw new QueryError(`no such table: ${select.table}`);
    }
    const definition = parseCreateTable(table.sql);

    const columns = expandStar(select.columns, definition);
    for (const column of columns) {
      checkColumns(column, definition);
    }
    if (select.where !== null) {
      checkColumns(select.where, definition);
    }

    // COUNT(*) on its own: no need to look at the rows themselves.
    const counting = columns.some((column) => column.kind === "countStar");
    if (counting && columns.length > 1) {
      throw new QueryError("COUNT(*) can't be mixed with other columns here");
    }
    if (counting && select.where === null) {
      return `${this.#btree.countRows(table.rootPage)}\n`;
    }

    let count = 0;
    const lines = [];
    this.#forEachCandidate(schema, table, definition, select.where, (rowid, payload) => {
      if (select.limit !== null && count >= select.limit) {
        return;
      }
      const row = new Row(rowid, decode(payload, this.#database.textDecoder), definition);
      if (select.where !== null && !isTrue(evaluate(select.where, row))) {
        return;
      }
      count++;
      if (!counting) {
        lines.push(columns.map((column) => format(evaluate(column, row))).join("|") + "\n");
      }
    });
    return counting ? `${count}\n` : lines.join("");
  }

  /**
   * Visits the rows that might match. With an index on a column the WHERE
   * clause pins to one value, that's only the rows the index points at.
   * Otherwise it's every row in the table.
   */
  #forEachCandidate(schema, table, definition, where, visit) {
    for (const entry of schema) {
      if (entry.type !== "index" || entry.sql === null || !equalsIgnoreCase(entry.tableName, table.tableName)) {
        continue; // indexes without SQL are SQLite's own, for UNIQUE constraints
      }
      let index;
      try {
        index = parseCreateIndex(entry.sql);
      } catch (error) {
        if (error instanceof SqlError) {
          continue; // an index on an expression, which the parser doesn't follow
        }
        throw error;
      }
      const key = index.partial ? null : equalityKey(where, index.columns[0]);
      if (key === null) {
        continue;
      }
      const rowids = [];
      this.#btree.searchIndex(entry.rootPage, key, (rowid) => rowids.push(rowid));
      for (const rowid of rowids) {
        const payload = this.#btree.findRow(table.rootPage, rowid);
        if (payload !== null) {
          visit(rowid, payload);
        }
      }
      return;
    }
    this.#btree.scanTable(table.rootPage, visit);
  }
}

/**
 * If every matching row must have column = some literal, returns that literal.
 * That holds for "column = literal" on its own, or as one side of an AND.
 */
function equalityKey(where, column) {
  if (where === null || where.kind !== "binary") {
    return null;
  }
  const { operator, left, right } = where;
  if (operator === "AND") {
    return equalityKey(left, column) ?? equalityKey(right, column);
  }
  if (operator !== "=") {
    return null;
  }
  // Text keys only: the index stores numbers and text differently, and a
  // numeric literal against a text column would need type conversions.
  if (isColumn(left, column) && isText(right)) {
    return right.value;
  }
  if (isColumn(right, column) && isText(left)) {
    return left.value;
  }
  return null;
}

function isColumn(expr, name) {
  return expr.kind === "column" && equalsIgnoreCase(expr.name, name);
}

function isText(expr) {
  return expr.kind === "literal" && typeof expr.value === "string";
}

function expandStar(columns, definition) {
  return columns.flatMap((column) =>
    column.kind === "star" ? definition.columns.map((name) => ({ kind: "column", name })) : [column]);
}

function checkColumns(expr, definition) {
  if (expr.kind === "column") {
    if (Row.indexOf(definition, expr.name) < 0 && !isRowidName(expr.name)) {
      throw new QueryError(`no such column: ${expr.name}`);
    }
  } else if (expr.kind === "binary") {
    checkColumns(expr.left, definition);
    checkColumns(expr.right, definition);
  }
}

function isRowidName(name) {
  const lower = name.toLowerCase();
  return lower === "rowid" || lower === "oid" || lower === "_rowid_";
}

/** One decoded row, with the INTEGER PRIMARY KEY column filled in from the rowid. */
class Row {
  constructor(rowid, values, definition) {
    this.rowid = rowid;
    this.values = values;
    this.definition = definition;
  }

  static indexOf(definition, name) {
    return definition.columns.findIndex((column) => equalsIgnoreCase(column, name));
  }

  get(name) {
    const index = Row.indexOf(this.definition, name);
    if (index < 0) {
      return this.rowid; // checkColumns already made sure this is rowid, oid or _rowid_
    }
    if (index === this.definition.rowidAlias) {
      return this.rowid;
    }
    // Rows written before an ALTER TABLE ADD COLUMN are short the new columns.
    const value = index < this.values.length ? this.values[index] : null;
    if (typeof value === "bigint" && this.definition.isReal(index)) {
      return Number(value);
    }
    return value;
  }
}

/** Booleans come out as 1n, 0n or null (unknown), as in SQL. */
function evaluate(expr, row) {
  switch (expr.kind) {
    case "column":
      return row.get(expr.name);
    case "literal":
      return expr.value;
    case "binary":
      break;
    default:
      throw new Error(`can't evaluate ${expr.kind} per row`);
  }
  const { operator, left, right } = expr;
  if (operator === "AND") {
    const a = evaluate(left, row);
    if (a !== null && !isTrue(a)) {
      return 0n;
    }
    const b = evaluate(right, row);
    if (b !== null && !isTrue(b)) {
      return 0n;
    }
    return a === null || b === null ? null : 1n;
  }
  if (operator === "OR") {
    const a = evaluate(left, row);
    if (isTrue(a)) {
      return 1n;
    }
    const b = evaluate(right, row);
    if (isTrue(b)) {
      return 1n;
    }
    return a === null || b === null ? null : 0n;
  }
  return compare(operator, evaluate(left, row), evaluate(right, row));
}

function compare(operator, a, b) {
  if (a === null || b === null) {
    return null; // anything compared with NULL is unknown
  }
  const c = compareLoosely(a, b);
  let result;
  switch (operator) {
    case "=": result = c === 0; break;
    case "!=": result = c !== 0; break;
    case "<": result = c < 0; break;
    case "<=": result = c <= 0; break;
    case ">": result = c > 0; break;
    case ">=": result = c >= 0; break;
    default: throw new Error(`unknown operator ${operator}`);
  }
  return result ? 1n : 0n;
}

function isTrue(value) {
  if (typeof value === "bigint") {
    return value !== 0n;
  }
  if (typeof value === "number") {
    return value !== 0;
  }
  if (typeof value === "string") {
    const number = parseDouble(strip(value));
    return number !== null && number !== 0;
  }
  return false; // null, or a blob
}
