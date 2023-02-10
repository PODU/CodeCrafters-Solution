import { Database } from "./database.js";
import { Query, QueryError } from "./query.js";
import { parseSelect } from "./sql.js";
import { strip } from "./values.js";

/** ./your_program.sh <database path> <command> */
function main() {
  const args = process.argv.slice(2);
  if (args.length < 2) {
    process.stderr.write("usage: ./your_program.sh <database path> <command>\n");
    process.exit(1);
  }

  // Lines end in "\n" even on Windows, the way the sqlite3 shell prints them.
  // The whole output is written in one go at the end, so an error halfway
  // through a query doesn't leave half its rows printed.
  let database = null;
  try {
    database = Database.open(args[0]);
    const command = strip(args[1]);
    let output;
    if (command === ".dbinfo") {
      output = dbinfo(database);
    } else if (command === ".tables") {
      output = tables(database);
    } else if (command.startsWith(".")) {
      throw new QueryError(`unknown command: ${command}`);
    } else {
      output = new Query(database).run(parseSelect(command));
    }
    process.stdout.write(output);
  } catch (error) {
    process.stderr.write(`Error: ${error.message}\n`);
    // Not process.exit(), which could cut off output still being written to a pipe.
    process.exitCode = 1;
  } finally {
    database?.close();
  }
}

function dbinfo(database) {
  const tables = database.schema().filter((entry) => entry.type === "table").length;
  return `database page size: ${database.pageSize}\nnumber of tables: ${tables}\n`;
}

/** Like the sqlite3 shell: sorted, and without SQLite's own sqlite_ tables. */
function tables(database) {
  return database.schema()
    .filter((entry) => entry.type === "table" && !entry.name.startsWith("sqlite_"))
    .map((entry) => entry.name)
    .sort()
    .join(" ") + "\n";
}

main();
