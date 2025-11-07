using System.Runtime.InteropServices;
using System.Text;

namespace CodeCrafters.Shell;

/// <summary>The read-eval-print loop, plus the state that builtins are allowed to change.</summary>
public sealed class Shell
{
    private const string Prompt = "$ ";

    public History History { get; } = new();
    public JobTable Jobs { get; } = new();
    public SortedDictionary<string, string?> Variables { get; } = new(StringComparer.Ordinal); // null: declared, no value
    public Dictionary<string, string> CompletionScripts { get; } = [];
    public string WorkingDirectory { get; private set; } = Directory.GetCurrentDirectory();

    // Straight to the descriptors, flushed on every write: a prompt has no newline after it.
    public TextWriter Stdout { get; } =
        new StreamWriter(Console.OpenStandardOutput(), new UTF8Encoding(false)) { AutoFlush = true, NewLine = "\n" };
    public TextWriter Stderr { get; } =
        new StreamWriter(Console.OpenStandardError(), new UTF8Encoding(false)) { AutoFlush = true, NewLine = "\n" };

    private readonly Runner _runner;
    private readonly LineEditor _editor;

    public Shell()
    {
        _runner = new Runner(this, new Builtins(this));
        _editor = new LineEditor(this, new Completer(this));
    }

    public int Run()
    {
        string? historyFile = Environment.GetEnvironmentVariable("HISTFILE");
        if (historyFile is not null) History.LoadAtStartup(Resolve(historyFile));

        int status = 0;
        try
        {
            while (true)
            {
                Jobs.Report(Stdout, includeRunning: false);
                string? line = _editor.ReadLine(Prompt);
                if (line is null) break;
                if (string.IsNullOrWhiteSpace(line)) continue;
                History.Add(line);
                Execute(line);
            }
        }
        catch (ExitRequest exit)
        {
            status = exit.Status;
        }

        if (historyFile is not null)
        {
            try
            {
                History.AppendUnsavedTo(Resolve(historyFile));
            }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException)
            {
                // on the way out there's nobody left to tell
            }
        }
        return status;
    }

    private void Execute(string line)
    {
        ParsedLine parsed;
        try
        {
            parsed = Parser.Parse(line, Variable);
        }
        catch (ShellSyntaxException e)
        {
            Stderr.Write(e.Message + "\n");
            return;
        }
        if (parsed.Commands.Count == 0) return;

        var pipeline = _runner.Start(parsed.Commands, parsed.Background);
        if (parsed.Background)
        {
            string command = line.Trim().TrimEnd('&').Trim();
            int number = Jobs.Add(pipeline, command);
            Stdout.Write($"[{number}] {pipeline.Pid}\n");
            pipeline.ReleaseOutput();
        }
        else
        {
            pipeline.Wait();
        }
    }

    /// <summary>Shell variables win, then the environment.</summary>
    public string? Variable(string name) =>
        Variables.GetValueOrDefault(name) ?? Environment.GetEnvironmentVariable(name);

    /// <summary>An absolute, lexically normalised path; symlinks are left alone.</summary>
    public string Resolve(string path) => Path.TrimEndingDirectorySeparator(Path.GetFullPath(path, WorkingDirectory));

    public void ChangeDirectory(string directory)
    {
        WorkingDirectory = directory;
        Directory.SetCurrentDirectory(directory);
    }
}

public static class Program
{
    public static int Main()
    {
        // Ctrl-C goes to the whole foreground process group. It should stop the running
        // command and leave the shell alone; children get the default action back.
        using var interrupt = PosixSignalRegistration.Create(PosixSignal.SIGINT, context => context.Cancel = true);
        return new Shell().Run();
    }
}
