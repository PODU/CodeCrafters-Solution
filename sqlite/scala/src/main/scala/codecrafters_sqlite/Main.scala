package codecrafters_sqlite

import java.io.{IOException, PrintStream}
import java.nio.charset.StandardCharsets
import java.nio.file.Path
import scala.util.Using

object Main:
  def main(args: Array[String]): Unit =
    if args.length < 2 then
      System.err.println("usage: ./your_program.sh <database path> <command>")
      sys.exit(1)

    // Lines end in "\n" even on Windows, the way the sqlite3 shell prints them.
    val out = new PrintStream(System.out, false, StandardCharsets.UTF_8)
    try
      Using.resource(Database.open(Path.of(args(0)))) { database =>
        args(1).strip() match
          case ".dbinfo" => dbinfo(database, out)
          case ".tables" => tables(database, out)
          case command if command.startsWith(".") => throw Query.QueryException(s"unknown command: $command")
          case command => Query(database).run(Sql.parseSelect(command), out)
        out.flush()
      }
    catch
      case e @ (_: Query.QueryException | _: IllegalArgumentException | _: IOException) =>
        out.flush()
        System.err.println(s"Error: ${e.getMessage}")
        sys.exit(1)

  private def dbinfo(database: Database, out: PrintStream): Unit =
    val tables = database.schema().count(_.kind == "table")
    out.print(s"database page size: ${database.pageSize}\n")
    out.print(s"number of tables: $tables\n")

  // Like the sqlite3 shell: sorted, internal sqlite_ tables hidden.
  private def tables(database: Database, out: PrintStream): Unit =
    val names = database.schema()
      .filter(entry => entry.kind == "table" && !entry.name.startsWith("sqlite_"))
      .map(_.name)
      .sorted
    out.print(names.mkString(" ") + "\n")
