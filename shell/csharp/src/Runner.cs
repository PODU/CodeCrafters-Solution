using System.ComponentModel;
using System.Diagnostics;
using System.Text;

namespace CodeCrafters.Shell;

/// <summary>Everything started for one line. Its fate is decided by the last command.</summary>
public sealed class Pipeline(List<Process> processes, Process? last, List<Task> lastOutput, Stream? heldOutput = null)
{
    private static readonly TimeSpan StragglerGrace = TimeSpan.FromMilliseconds(200);

    public bool IsFinished => last is null || last.HasExited;

    public void Wait()
    {
        if (last is not null)
        {
            last.WaitForExit();
            // Whatever it wrote is still on its way to a file or the next stage.
            Task.WaitAll(lastOutput.ToArray(), TimeSpan.FromSeconds(1));
        }
        // `tail -f f | head -n 5` would hang if we waited for tail, which only notices that
        // head is gone on its next write. So the rest get a moment, then they're stopped.
        var deadline = DateTime.UtcNow + StragglerGrace;
        foreach (var process in processes)
        {
            var left = deadline - DateTime.UtcNow;
            if (left > TimeSpan.Zero) process.WaitForExit(left);
        }
        StopStragglers();
    }

    public void StopStragglers()
    {
        foreach (var process in processes)
        {
            try
            {
                if (!process.HasExited) process.Kill();
            }
            catch (InvalidOperationException)
            {
                // it exited in the meantime
            }
        }
    }

    /// <summary>Lets a background job's output through, once its `[1] 1234` line is out.</summary>
    public void ReleaseOutput()
    {
        if (heldOutput is not null) Runner.Pump(heldOutput, Console.OpenStandardOutput());
    }

    /// <summary>`[1] 1234` shows the last program, or the shell itself for an all-builtin job.</summary>
    public int Pid => (last ?? processes.LastOrDefault())?.Id ?? Environment.ProcessId;
}

/// <summary>Starts programs and builtins and connects them, copying data between them.</summary>
public sealed class Runner(Shell shell, Builtins builtins)
{
    // In a pipeline each part is really a subshell, so these can't affect the shell.
    private static readonly HashSet<string> ShellOnly = ["cd", "exit"];

    /// <summary>Where a command's output goes. Null means "wherever the pipeline sends it".</summary>
    private sealed record Targets(string? Stdout, string? Stderr);

    public Pipeline Start(List<Command> commands, bool background)
    {
        int count = commands.Count;
        var targets = commands.Select(OpenRedirections).ToArray();
        var processes = new Process?[count];

        // Start the programs first, so that everything has a stdin to write to below.
        for (int i = 0; i < count; i++)
        {
            var command = commands[i];
            if (targets[i] is not { } target || command.Argv.Count == 0 || Builtins.Names.Contains(command.Argv[0])) continue;
            if (builtins.Locate(command.Argv[0]) is null) continue;
            // A background job's output goes through us, so it can't beat its `[1] 1234` line:
            // Process.Start only returns once the program is already running.
            processes[i] = Spawn(command, target, redirectStdin: i > 0 || background, redirectStdout: target.Stdout is not null || i < count - 1 || background);
            if (i == 0 && background) processes[i]?.StandardInput.Close(); // nothing to read
        }

        var lastOutput = new List<Task>();
        Stream? heldOutput = null;
        for (int i = 0; i < count; i++)
        {
            var process = processes[i];
            var next = i + 1 < count ? processes[i + 1] : null;
            if (process is null) continue;
            var target = targets[i]!;
            var copies = new List<Task>();
            if (process.StartInfo.RedirectStandardOutput)
            {
                var output = process.StandardOutput.BaseStream;
                if (target.Stdout is not null) copies.Add(Pump(output, AppendTo(target.Stdout)));
                else if (next is not null) copies.Add(Pump(output, next.StandardInput.BaseStream));
                else if (i == count - 1) heldOutput = output;
                // Builtins never read stdin, so this is thrown away. Closing it instead would
                // make `ls | type exit` complain: .NET's children ignore SIGPIPE, so they get
                // EPIPE. Endless writers are stopped once the pipeline is done.
                else _ = Pump(output, Stream.Null);
            }
            if (target.Stderr is not null) copies.Add(Pump(process.StandardError.BaseStream, AppendTo(target.Stderr)));
            // A program after one whose output went to a file reads nothing.
            if (i > 0 && processes[i - 1] is not null && targets[i - 1]?.Stdout is not null) process.StandardInput.Close();
            if (i == count - 1) lastOutput = copies;
        }

        // Then the builtins (and unknown commands), which run to completion right away.
        bool inline = count == 1 && !background;
        for (int i = 0; i < count; i++)
        {
            if (processes[i] is not null) continue;
            var next = i + 1 < count ? processes[i + 1] : null;
            TextWriter? sink = i == count - 1 ? null
                : next is not null ? Writer(next.StandardInput.BaseStream)
                : TextWriter.Null;
            RunInternally(commands[i], targets[i], sink, inSubshell: !inline);
        }

        return new Pipeline(processes.OfType<Process>().ToList(), processes[count - 1], lastOutput, heldOutput);
    }

    private Process? Spawn(Command command, Targets targets, bool redirectStdin, bool redirectStdout)
    {
        // FileName is the name as typed: .NET finds it on PATH and passes it on as argv[0],
        // so the program sees its own short name, the way it would under a real shell.
        var info = new ProcessStartInfo(command.Argv[0])
        {
            UseShellExecute = false,
            WorkingDirectory = shell.WorkingDirectory,
            RedirectStandardInput = redirectStdin,
            RedirectStandardOutput = redirectStdout,
            RedirectStandardError = targets.Stderr is not null,
        };
        foreach (string arg in command.Argv.Skip(1)) info.ArgumentList.Add(arg);
        try
        {
            return Process.Start(info);
        }
        catch (Win32Exception e)
        {
            shell.Stderr.Write($"{command.Argv[0]}: {e.Message}\n");
            return null;
        }
    }

    /// <summary>
    /// Creates or truncates every target up front, like a shell does before running anything.
    /// After that every writer appends, so `cmd > f 2> f` doesn't overwrite itself. Null,
    /// after complaining, if a target can't be opened.
    /// </summary>
    private Targets? OpenRedirections(Command command)
    {
        string? stdout = null, stderr = null;
        foreach (var redirection in command.Redirections)
        {
            string path = shell.Resolve(redirection.Target);
            try
            {
                new FileStream(path, redirection.Append ? FileMode.Append : FileMode.Create, FileAccess.Write).Dispose();
            }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException)
            {
                string reason = Directory.Exists(path) ? "Is a directory"
                    : e is UnauthorizedAccessException ? "Permission denied"
                    : "No such file or directory";
                shell.Stderr.Write($"{redirection.Target}: {reason}\n");
                return null;
            }
            if (redirection.Fd == 2) stderr = path;
            else stdout = path;
        }
        return new Targets(stdout, stderr);
    }

    private static FileStream AppendTo(string path) => new(path, FileMode.Append, FileAccess.Write, FileShare.ReadWrite);

    private static StreamWriter Writer(Stream stream) => new(stream, new UTF8Encoding(false)) { AutoFlush = true, NewLine = "\n" };

    /// <summary>Moves bytes along as they arrive. `tail -f | head` can't wait for a full buffer.</summary>
    internal static Task Pump(Stream from, Stream to) => Task.Run(async () =>
    {
        var buffer = new byte[8192];
        try
        {
            int length;
            while ((length = await from.ReadAsync(buffer)) > 0)
            {
                await to.WriteAsync(buffer.AsMemory(0, length));
                await to.FlushAsync();
            }
        }
        catch (Exception e) when (e is IOException or ObjectDisposedException)
        {
            // The reader has gone away. Closing our end gives the writer SIGPIPE.
        }
        finally
        {
            from.Dispose();
            try
            {
                to.Dispose();
            }
            catch (IOException)
            {
                // a broken pipe on the final flush
            }
        }
    });

    /// <summary>Runs a builtin, or reports an unknown command, which obeys 2> just the same.</summary>
    private void RunInternally(Command command, Targets? targets, TextWriter? sink, bool inSubshell)
    {
        var opened = new List<TextWriter>();
        try
        {
            if (targets is null || command.Argv.Count == 0) return;
            TextWriter Open(string path)
            {
                var writer = Writer(AppendTo(path));
                opened.Add(writer);
                return writer;
            }
            var output = targets.Stdout is not null ? Open(targets.Stdout) : sink ?? shell.Stdout;
            var error = targets.Stderr is not null ? Open(targets.Stderr) : shell.Stderr;
            string name = command.Argv[0];
            if (!Builtins.Names.Contains(name)) error.Write($"{name}: command not found\n");
            else if (!(inSubshell && ShellOnly.Contains(name))) builtins.Run(command.Argv, output, error);
        }
        catch (IOException)
        {
            // whoever was reading has gone away
        }
        finally
        {
            foreach (var writer in opened) writer.Dispose();
            try
            {
                if (sink is not null && sink != TextWriter.Null) sink.Dispose();
            }
            catch (IOException)
            {
                // a broken pipe on the final flush
            }
        }
    }
}

public sealed class JobTable
{
    private sealed record Job(int Number, Pipeline Pipeline, string Command);

    private readonly List<Job> _jobs = [];

    /// <summary>One above the newest job's number, so numbers free up as jobs finish.</summary>
    public int Add(Pipeline pipeline, string command)
    {
        int number = _jobs.Count == 0 ? 1 : _jobs[^1].Number + 1;
        _jobs.Add(new Job(number, pipeline, command));
        return number;
    }

    /// <summary>Prints finished jobs, and running ones too for the jobs builtin, then forgets the finished.</summary>
    public void Report(TextWriter output, bool includeRunning)
    {
        var finished = new List<Job>();
        for (int i = 0; i < _jobs.Count; i++)
        {
            var job = _jobs[i];
            char marker = (_jobs.Count - 1 - i) switch { 0 => '+', 1 => '-', _ => ' ' };
            if (job.Pipeline.IsFinished)
            {
                output.Write($"[{job.Number}]{marker}  {"Done",-24}{job.Command}\n");
                finished.Add(job);
            }
            else if (includeRunning)
            {
                output.Write($"[{job.Number}]{marker}  {"Running",-24}{job.Command} &\n");
            }
        }
        foreach (var job in finished)
        {
            job.Pipeline.StopStragglers();
            _jobs.Remove(job);
        }
    }
}
