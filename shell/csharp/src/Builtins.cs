using System.Text.RegularExpressions;

namespace CodeCrafters.Shell;

/// <summary>Thrown by the exit builtin and caught by the main loop.</summary>
public sealed class ExitRequest(int status) : Exception
{
    public int Status { get; } = status;
}

/// <summary>Looks through the directories in PATH.</summary>
public static class PathSearch
{
    private static IEnumerable<string> Directories() =>
        (Environment.GetEnvironmentVariable("PATH") ?? "").Split(Path.PathSeparator, StringSplitOptions.RemoveEmptyEntries);

    public static bool IsExecutableFile(string path)
    {
        if (!File.Exists(path)) return false;
        if (OperatingSystem.IsWindows()) return true;
        const UnixFileMode anyExecute = UnixFileMode.UserExecute | UnixFileMode.GroupExecute | UnixFileMode.OtherExecute;
        return (File.GetUnixFileMode(path) & anyExecute) != 0;
    }

    /// <summary>Full path of the first executable with this name, or null.</summary>
    public static string? Find(string name) =>
        Directories().Select(dir => Path.Join(dir, name)).FirstOrDefault(IsExecutableFile);

    public static IEnumerable<string> StartingWith(string prefix)
    {
        foreach (string dir in Directories())
        {
            string[] entries;
            try
            {
                entries = Directory.GetFiles(dir);
            }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException or ArgumentException)
            {
                continue; // PATH often lists directories that don't exist
            }
            foreach (string entry in entries)
            {
                string name = Path.GetFileName(entry);
                if (name.StartsWith(prefix, StringComparison.Ordinal) && IsExecutableFile(entry)) yield return name;
            }
        }
    }
}

public sealed class History
{
    private readonly List<string> _entries = [];

    // Entries before this index are already on disk, so `history -a` skips them.
    private int _saved;

    public IReadOnlyList<string> Entries => _entries;

    public void Add(string line) => _entries.Add(line);

    public void Clear()
    {
        _entries.Clear();
        _saved = 0;
    }

    /// <summary>The most recent entries, numbered from 1 over the whole history.</summary>
    public string Format(int limit)
    {
        var text = new System.Text.StringBuilder();
        for (int i = Math.Max(0, _entries.Count - limit); i < _entries.Count; i++)
            text.Append($"{i + 1,5}  {_entries[i]}\n");
        return text.ToString();
    }

    public void ReadFrom(string path) =>
        _entries.AddRange(File.ReadAllLines(path).Where(line => !string.IsNullOrWhiteSpace(line)));

    public void WriteTo(string path)
    {
        File.WriteAllText(path, string.Concat(_entries.Select(e => e + "\n")));
        _saved = _entries.Count;
    }

    public void AppendUnsavedTo(string path)
    {
        File.AppendAllText(path, string.Concat(_entries.Skip(_saved).Select(e => e + "\n")));
        _saved = _entries.Count;
    }

    /// <summary>A missing HISTFILE just means starting with no history.</summary>
    public void LoadAtStartup(string path)
    {
        try
        {
            ReadFrom(path);
        }
        catch (IOException)
        {
            // Normal on a first run. The file gets created on the way out.
        }
        _saved = _entries.Count;
    }
}

public sealed class Builtins(Shell shell)
{
    public static readonly HashSet<string> Names =
        ["cd", "complete", "declare", "echo", "exit", "history", "jobs", "pwd", "type"];

    /// <summary>Where running this name would land: a PATH search, unless it has a slash.</summary>
    public string? Locate(string name)
    {
        if (!name.Contains('/')) return PathSearch.Find(name);
        string path = shell.Resolve(name);
        return PathSearch.IsExecutableFile(path) ? path : null;
    }

    public void Run(List<string> argv, TextWriter output, TextWriter error)
    {
        var args = argv.Skip(1).ToList();
        switch (argv[0])
        {
            case "echo": output.Write(string.Join(' ', args) + "\n"); break;
            case "exit": throw new ExitRequest(args.Count == 0 ? 0 : int.TryParse(args[0], out int status) ? status : 2);
            case "pwd": output.Write(shell.WorkingDirectory + "\n"); break;
            case "cd": Cd(args, error); break;
            case "type": Type(args, output, error); break;
            case "history": HistoryBuiltin(args, output, error); break;
            case "jobs": shell.Jobs.Report(output, includeRunning: true); break;
            case "complete": Complete(args, output, error); break;
            case "declare": Declare(args, output, error); break;
        }
    }

    private void Type(List<string> names, TextWriter output, TextWriter error)
    {
        foreach (string name in names)
        {
            if (Names.Contains(name)) output.Write($"{name} is a shell builtin\n");
            else if (Locate(name) is { } location) output.Write($"{name} is {location}\n");
            else error.Write($"{name}: not found\n");
        }
    }

    private void Cd(List<string> args, TextWriter error)
    {
        string? target = args.Count > 0 ? args[0] : shell.Variable("HOME");
        if (target is null)
        {
            error.Write("cd: HOME not set\n");
            return;
        }
        // Resolve normalises without following symlinks, so pwd shows the path the user
        // went through.
        string directory = shell.Resolve(target);
        if (Directory.Exists(directory)) shell.ChangeDirectory(directory);
        else if (File.Exists(directory)) error.Write($"cd: {target}: Not a directory\n");
        else error.Write($"cd: {target}: No such file or directory\n");
    }

    private void HistoryBuiltin(List<string> args, TextWriter output, TextWriter error)
    {
        var history = shell.History;
        if (args.Count == 0)
        {
            output.Write(history.Format(int.MaxValue));
            return;
        }
        string option = args[0];
        if (option is "-r" or "-w" or "-a")
        {
            string? file = args.Count > 1 ? args[1] : Environment.GetEnvironmentVariable("HISTFILE");
            if (file is null)
            {
                error.Write($"history: {option}: needs a file name\n");
                return;
            }
            string path = shell.Resolve(file);
            try
            {
                if (option == "-r") history.ReadFrom(path);
                else if (option == "-w") history.WriteTo(path);
                else history.AppendUnsavedTo(path);
            }
            catch (Exception e) when (e is FileNotFoundException or DirectoryNotFoundException)
            {
                error.Write($"history: {file}: No such file or directory\n");
            }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException)
            {
                error.Write($"history: {file}: {e.Message}\n");
            }
        }
        else if (option == "-c")
        {
            history.Clear();
        }
        else if (option.All(char.IsAsciiDigit) && int.TryParse(option, out int limit))
        {
            output.Write(history.Format(limit));
        }
        else
        {
            error.Write($"history: {option}: numeric argument required\n");
        }
    }

    private void Complete(List<string> args, TextWriter output, TextWriter error)
    {
        var scripts = shell.CompletionScripts;
        string option = args.Count > 0 ? args[0] : "-p";
        var names = args.Skip(1).ToList();
        switch (option)
        {
            case "-C":
                if (names.Count < 2)
                {
                    error.Write("complete: usage: complete -C script name [name ...]\n");
                    return;
                }
                foreach (string name in names.Skip(1)) scripts[name] = names[0];
                break;
            case "-r":
                if (names.Count == 0) scripts.Clear();
                foreach (string name in names) scripts.Remove(name);
                break;
            case "-p":
                foreach (string name in names.Count == 0 ? scripts.Keys.Order(StringComparer.Ordinal).ToList() : names)
                {
                    if (scripts.TryGetValue(name, out string? script)) output.Write($"complete -C '{script}' {name}\n");
                    else error.Write($"complete: {name}: no completion specification\n");
                }
                break;
            default:
                error.Write($"complete: {option}: invalid option\n");
                break;
        }
    }

    private void Declare(List<string> args, TextWriter output, TextWriter error)
    {
        var variables = shell.Variables;
        if (args.Count == 0 || (args.Count == 1 && args[0] == "-p"))
        {
            foreach (string name in variables.Keys) Describe(name, output, error); // a SortedDictionary
            return;
        }
        if (args[0] == "-p")
        {
            foreach (string name in args.Skip(1)) Describe(name, output, error);
            return;
        }
        foreach (string assignment in args)
        {
            int equals = assignment.IndexOf('=');
            string name = equals < 0 ? assignment : assignment[..equals];
            if (!Parser.IsValidName(name)) error.Write($"declare: `{assignment}': not a valid identifier\n");
            else if (equals >= 0) variables[name] = assignment[(equals + 1)..];
            else variables.TryAdd(name, null); // declared, but with no value yet
        }
    }

    private void Describe(string name, TextWriter output, TextWriter error)
    {
        if (shell.Variables.TryGetValue(name, out string? value))
        {
            output.Write(value is null ? $"declare -- {name}\n" : $"declare -- {name}=\"{Escape(value)}\"\n");
        }
        else if (Environment.GetEnvironmentVariable(name) is { } env)
        {
            output.Write($"declare -x {name}=\"{Escape(env)}\"\n");
        }
        else
        {
            error.Write($"declare: {name}: not found\n");
        }
    }

    private static string Escape(string value) => Regex.Replace(value, "([\\\\\"$`])", "\\$1");
}
