const int Port = 9092;
const string DefaultLogDirectory = "/tmp/kraft-combined-logs";

string logDirectory = args.Length > 0 ? LogDirectoryFrom(args[0]) : DefaultLogDirectory;
new Broker(Port, logDirectory).Run();

// Takes log.dirs from server.properties, the same place a real broker looks.
static string LogDirectoryFrom(string propertiesFile)
{
    if (!File.Exists(propertiesFile))
    {
        return DefaultLogDirectory;
    }
    foreach (string rawLine in File.ReadAllLines(propertiesFile))
    {
        string line = rawLine.Trim();
        if (line.Length == 0 || line.StartsWith('#') || line.StartsWith('!'))
        {
            continue;
        }
        int separator = line.IndexOfAny(['=', ':']);
        if (separator < 0 || line[..separator].Trim() != "log.dirs")
        {
            continue;
        }
        // log.dirs can list several directories. We only ever use the first.
        return line[(separator + 1)..].Split(',')[0].Trim();
    }
    return DefaultLogDirectory;
}
