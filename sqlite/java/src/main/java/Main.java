import java.io.IOException;
import java.io.PrintStream;
import java.nio.charset.StandardCharsets;
import java.nio.file.Path;
import java.util.List;

public class Main {
    public static void main(String[] args) {
        if (args.length < 2) {
            System.err.println("usage: ./your_program.sh <database path> <command>");
            System.exit(1);
        }

        // Lines end in "\n" even on Windows, the way the sqlite3 shell prints them.
        PrintStream out = new PrintStream(System.out, false, StandardCharsets.UTF_8);
        try (Database database = Database.open(Path.of(args[0]))) {
            String command = args[1].strip();
            switch (command) {
                case ".dbinfo" -> dbinfo(database, out);
                case ".tables" -> tables(database, out);
                default -> {
                    if (command.startsWith(".")) {
                        throw new Query.QueryException("unknown command: " + command);
                    }
                    new Query(database).run(Sql.parseSelect(command), out);
                }
            }
            out.flush();
        } catch (Query.QueryException | IllegalArgumentException | IOException e) {
            out.flush();
            System.err.println("Error: " + e.getMessage());
            System.exit(1);
        }
    }

    private static void dbinfo(Database database, PrintStream out) throws IOException {
        long tables = database.schema().stream().filter(entry -> entry.type().equals("table")).count();
        out.print("database page size: " + database.pageSize + "\n");
        out.print("number of tables: " + tables + "\n");
    }

    /** Like the sqlite3 shell: sorted, and without SQLite's own sqlite_ tables. */
    private static void tables(Database database, PrintStream out) throws IOException {
        List<String> names = database.schema().stream()
                .filter(entry -> entry.type().equals("table") && !entry.name().startsWith("sqlite_"))
                .map(Database.SchemaEntry::name)
                .sorted()
                .toList();
        out.print(String.join(" ", names) + "\n");
    }
}
