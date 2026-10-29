import { Database, DatabaseError } from "./database.ts";
import { Query, QueryError } from "./query.ts";
import { parseSelect, SqlError } from "./sql.ts";

function main(): void {
  const args = process.argv.slice(2);
  if (args.length < 2) {
    console.error("usage: ./your_program.sh <database path> <command>");
    process.exit(1);
  }

  // "\n" line endings everywhere, like the sqlite3 shell. Set exitCode instead
  // of calling process.exit, which can truncate output still going to a pipe.
  let database: Database | null = null;
  try {
    database = Database.open(args[0]!);
    const command = args[1]!.trim();
    switch (command) {
      case ".dbinfo":
        process.stdout.write(dbinfo(database));
        break;
      case ".tables":
        process.stdout.write(tables(database));
        break;
      default:
        if (command.startsWith(".")) {
          throw new QueryError(`unknown command: ${command}`);
        }
        process.stdout.write(new Query(database).run(parseSelect(command)));
    }
  } catch (error) {
    if (!(error instanceof QueryError || error instanceof SqlError || error instanceof DatabaseError
        || isFileError(error))) {
      throw error;
    }
    console.error(`Error: ${error.message}`);
    process.exitCode = 1;
  } finally {
    database?.close();
  }
}

function dbinfo(database: Database): string {
  const tables = database.schema().filter((entry) => entry.type === "table").length;
  return `database page size: ${database.pageSize}\nnumber of tables: ${tables}\n`;
}

// Matches the sqlite3 shell: sorted, internal sqlite_ tables hidden.
function tables(database: Database): string {
  const names = database.schema()
    .filter((entry) => entry.type === "table" && !entry.name.startsWith("sqlite_"))
    .map((entry) => entry.name)
    .sort();
  return `${names.join(" ")}\n`;
}

// node:fs errors carry a code like "ENOENT".
function isFileError(error: unknown): error is NodeJS.ErrnoException {
  return error instanceof Error && typeof (error as NodeJS.ErrnoException).code === "string";
}

main();
