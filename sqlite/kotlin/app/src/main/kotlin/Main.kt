import java.io.IOException
import java.io.PrintStream
import java.nio.file.Path
import kotlin.system.exitProcess

/** ./your_program.sh <database path> <command> */
fun main(args: Array<String>) {
    if (args.size < 2) {
        System.err.println("usage: ./your_program.sh <database path> <command>")
        exitProcess(1)
    }

    // Lines end in "\n" even on Windows, the way the sqlite3 shell prints them.
    val out = PrintStream(System.out, false, Charsets.UTF_8)
    try {
        Database.open(Path.of(args[0])).use { database ->
            val command = args[1].trim(Character::isWhitespace)
            when (command) {
                ".dbinfo" -> dbinfo(database, out)
                ".tables" -> tables(database, out)
                else -> {
                    if (command.startsWith(".")) {
                        throw Query.QueryException("unknown command: $command")
                    }
                    Query(database).run(Sql.parseSelect(command), out)
                }
            }
            out.flush()
        }
    } catch (e: Exception) {
        if (e !is Query.QueryException && e !is IllegalArgumentException && e !is IOException) {
            throw e
        }
        out.flush()
        System.err.println("Error: ${e.message}")
        exitProcess(1)
    }
}

private fun dbinfo(database: Database, out: PrintStream) {
    val tables = database.schema().count { it.type == "table" }
    out.print("database page size: ${database.pageSize}\n")
    out.print("number of tables: $tables\n")
}

/** Like the sqlite3 shell: sorted, and without SQLite's own sqlite_ tables. */
private fun tables(database: Database, out: PrintStream) {
    val names = database.schema()
        .filter { it.type == "table" && !it.name.startsWith("sqlite_") }
        .map { it.name }
        .sorted()
    out.print(names.joinToString(" ") + "\n")
}
