import { BTree, type RowVisitor } from "./btree.ts";
import type { Database, SchemaEntry } from "./database.ts";
import { decode } from "./records.ts";
import {
  type CreateTable,
  equalsIgnoreCase,
  type Expr,
  parseCreateIndex,
  parseCreateTable,
  type Select,
  SqlError,
} from "./sql.ts";
import { compareLoosely, format, parseDouble, type Value } from "./values.ts";

export class QueryError extends Error {}

// Single-table SELECT; uses an index when the WHERE clause allows it.
export class Query {
  private readonly database: Database;
  private readonly btree: BTree;

  constructor(database: Database) {
    this.database = database;
    this.btree = new BTree(database);
  }

  run(select: Select): string {
    const schema = this.database.schema();
    const table = schema.find(
      (entry) => entry.type === "table" && equalsIgnoreCase(entry.tableName, select.table),
    );
    if (table === undefined) {
      throw new QueryError(`no such table: ${select.table}`);
    }
    if (table.sql === null) {
      throw new QueryError(`table ${select.table} has no CREATE TABLE statement`);
    }
    const definition = parseCreateTable(table.sql);

    const columns = expandStar(select.columns, definition);
    for (const column of columns) {
      checkColumns(column, definition);
    }
    if (select.where !== null) {
      checkColumns(select.where, definition);
    }

    // Bare COUNT(*) can be answered from cell counts alone.
    const counting = columns.some((column) => column.kind === "countStar");
    if (counting && columns.length > 1) {
      throw new QueryError("COUNT(*) can't be mixed with other columns here");
    }
    if (counting && select.where === null) {
      return `${this.btree.countRows(table.rootPage)}\n`;
    }

    let count = 0;
    const limit = select.limit === null ? Infinity : Number(select.limit);
    const output: string[] = [];
    this.forEachCandidate(schema, table, definition, select.where, (rowid, payload) => {
      if (count >= limit) {
        return;
      }
      const row = new Row(rowid, decode(payload, this.database.textEncoding), definition);
      if (select.where !== null && !isTrue(evaluate(select.where, row))) {
        return;
      }
      count++;
      if (!counting) {
        output.push(columns.map((column) => format(evaluate(column, row))).join("|"), "\n");
      }
    });
    return counting ? `${count}\n` : output.join("");
  }

  // If an index covers a column the WHERE pins to one value, visit only the
  // rows it points at; otherwise full scan.
  private forEachCandidate(schema: SchemaEntry[], table: SchemaEntry, definition: CreateTable,
                           where: Expr | null, visitor: RowVisitor): void {
    for (const entry of schema) {
      if (entry.type !== "index" || entry.sql === null || !equalsIgnoreCase(entry.tableName, table.tableName)) {
        continue; // SQL-less indexes are SQLite's autoindexes for UNIQUE
      }
      let index;
      try {
        index = parseCreateIndex(entry.sql);
      } catch (error) {
        if (error instanceof SqlError) {
          continue; // expression index; not supported by our parser
        }
        throw error;
      }
      const key = index.partial ? null : equalityKey(where, index.columns[0]!);
      if (key === null) {
        continue;
      }
      const rowids: bigint[] = [];
      this.btree.searchIndex(entry.rootPage, key, (rowid) => rowids.push(rowid));
      for (const rowid of rowids) {
        const payload = this.btree.findRow(table.rootPage, rowid);
        if (payload !== null) {
          visitor(rowid, payload);
        }
      }
      return;
    }
    this.btree.scanTable(table.rootPage, visitor);
  }
}

// The literal X if WHERE implies column = X (directly or under an AND).
function equalityKey(where: Expr | null, column: string): string | null {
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
  // Text keys only; numeric literals vs text columns would need affinity conversions.
  if (left.kind === "column" && equalsIgnoreCase(left.name, column)
      && right.kind === "literal" && typeof right.value === "string") {
    return right.value;
  }
  if (right.kind === "column" && equalsIgnoreCase(right.name, column)
      && left.kind === "literal" && typeof left.value === "string") {
    return left.value;
  }
  return null;
}

function expandStar(columns: Expr[], definition: CreateTable): Expr[] {
  return columns.flatMap((column): Expr[] =>
    column.kind === "star" ? definition.columns.map((name) => ({ kind: "column", name })) : [column],
  );
}

function checkColumns(expr: Expr, definition: CreateTable): void {
  if (expr.kind === "column") {
    if (columnIndex(definition, expr.name) < 0 && !isRowidName(expr.name)) {
      throw new QueryError(`no such column: ${expr.name}`);
    }
  } else if (expr.kind === "binary") {
    checkColumns(expr.left, definition);
    checkColumns(expr.right, definition);
  }
}

function isRowidName(name: string): boolean {
  const lower = name.toLowerCase();
  return lower === "rowid" || lower === "oid" || lower === "_rowid_";
}

function columnIndex(definition: CreateTable, name: string): number {
  return definition.columns.findIndex((column) => equalsIgnoreCase(column, name));
}

// An INTEGER PRIMARY KEY column is stored as NULL; its value is the rowid.
class Row {
  private readonly rowid: bigint;
  private readonly values: Value[];
  private readonly definition: CreateTable;

  constructor(rowid: bigint, values: Value[], definition: CreateTable) {
    this.rowid = rowid;
    this.values = values;
    this.definition = definition;
  }

  get(name: string): Value {
    const index = columnIndex(this.definition, name);
    if (index < 0) {
      return this.rowid; // checkColumns guarantees it's rowid/oid/_rowid_
    }
    if (index === this.definition.rowidAlias) {
      return this.rowid;
    }
    // Rows written before ALTER TABLE ADD COLUMN are missing the new columns.
    const value = index < this.values.length ? this.values[index]! : null;
    if (typeof value === "bigint" && this.definition.isReal(index)) {
      return Number(value);
    }
    return value;
  }
}

// Three-valued logic: 1, 0, or NULL.
function evaluate(expr: Expr, row: Row): Value {
  switch (expr.kind) {
    case "column":
      return row.get(expr.name);
    case "literal":
      return expr.value;
    case "binary":
      switch (expr.operator) {
        case "AND": {
          const a = evaluate(expr.left, row);
          if (a !== null && !isTrue(a)) {
            return 0n;
          }
          const b = evaluate(expr.right, row);
          if (b !== null && !isTrue(b)) {
            return 0n;
          }
          return a === null || b === null ? null : 1n;
        }
        case "OR": {
          const a = evaluate(expr.left, row);
          if (isTrue(a)) {
            return 1n;
          }
          const b = evaluate(expr.right, row);
          if (isTrue(b)) {
            return 1n;
          }
          return a === null || b === null ? null : 0n;
        }
        default:
          return compare(expr.operator, evaluate(expr.left, row), evaluate(expr.right, row));
      }
    default:
      throw new Error(`can't evaluate ${expr.kind} per row`);
  }
}

function compare(operator: string, a: Value, b: Value): Value {
  if (a === null || b === null) {
    return null;
  }
  const cmp = compareLoosely(a, b);
  let result: boolean;
  switch (operator) {
    case "=":
      result = cmp === 0;
      break;
    case "!=":
      result = cmp !== 0;
      break;
    case "<":
      result = cmp < 0;
      break;
    case "<=":
      result = cmp <= 0;
      break;
    case ">":
      result = cmp > 0;
      break;
    case ">=":
      result = cmp >= 0;
      break;
    default:
      throw new Error(`unknown operator ${operator}`);
  }
  return result ? 1n : 0n;
}

function isTrue(value: Value): boolean {
  if (typeof value === "bigint") {
    return value !== 0n;
  }
  if (typeof value === "number") {
    return value !== 0;
  }
  if (typeof value === "string") {
    const n = parseDouble(value.trim());
    return n !== null && n !== 0;
  }
  return false;
}
