using System.Text;

internal static class Program
{
    /// <summary>./your_program.sh &lt;database path&gt; &lt;command&gt;</summary>
    public static int Main(string[] args)
    {
        if (args.Length < 2)
        {
            Console.Error.WriteLine("usage: ./your_program.sh <database path> <command>");
            return 1;
        }

        // Lines end in "\n" even on Windows, the way the sqlite3 shell prints them.
        using var output = new StreamWriter(Console.OpenStandardOutput(), new UTF8Encoding(false));
        try
        {
            using Database database = Database.Open(args[0]);
            string command = args[1].Trim();
            switch (command)
            {
                case ".dbinfo":
                    DbInfo(database, output);
                    break;
                case ".tables":
                    Tables(database, output);
                    break;
                default:
                    if (command.StartsWith('.'))
                    {
                        throw new Query.QueryException("unknown command: " + command);
                    }
                    new Query(database).Run(Sql.ParseSelect(command), output);
                    break;
            }
            output.Flush();
        }
        catch (Exception e) when (e is Query.QueryException or ArgumentException or IOException or UnauthorizedAccessException)
        {
            output.Flush();
            Console.Error.WriteLine("Error: " + e.Message);
            return 1;
        }
        return 0;
    }

    private static void DbInfo(Database database, TextWriter output)
    {
        int tables = database.Schema().Count(entry => entry.Type == "table");
        output.Write("database page size: " + database.PageSize + "\n");
        output.Write("number of tables: " + tables + "\n");
    }

    /// <summary>Like the sqlite3 shell: sorted, and without SQLite's own sqlite_ tables.</summary>
    private static void Tables(Database database, TextWriter output)
    {
        List<string> names = database.Schema()
            .Where(entry => entry.Type == "table" && !entry.Name.StartsWith("sqlite_", StringComparison.Ordinal))
            .Select(entry => entry.Name)
            .Order(StringComparer.Ordinal)
            .ToList();
        output.Write(string.Join(" ", names) + "\n");
    }
}
