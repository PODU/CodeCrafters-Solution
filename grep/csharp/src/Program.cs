namespace codecrafters_grep;

public static class Program
{
    private const string Usage = "Usage: ./your_program.sh [-E] [-o] [-r] [--color=WHEN] PATTERN [FILE...]";

    public static int Main(string[] args)
    {
        var options = new Options();
        string? pattern = null;
        var files = new List<string>();
        var optionsOver = false;

        for (var i = 0; i < args.Length; i++)
        {
            var arg = args[i];
            if (optionsOver || !arg.StartsWith('-') || arg == "-")
            {
                if (pattern == null)
                {
                    pattern = arg;
                }
                else
                {
                    files.Add(arg);
                }
            }
            else if (arg == "--")
            {
                optionsOver = true;
            }
            else if (arg.StartsWith("--color", StringComparison.Ordinal))
            {
                var when = arg.StartsWith("--color=", StringComparison.Ordinal) ? arg["--color=".Length..] : "auto";
                ColorMode? color = when switch
                {
                    "always" => ColorMode.Always,
                    "never" => ColorMode.Never,
                    "auto" => ColorMode.Auto,
                    _ => null,
                };
                if (color is not { } chosen)
                {
                    return Fail($"invalid argument '{when}' for '--color'");
                }
                options.Color = chosen;
            }
            else if (arg == "-e" && i + 1 < args.Length)
            {
                pattern = args[++i];
            }
            else
            {
                // Short flags can be bunched together, as in -oE.
                foreach (var flag in arg[1..])
                {
                    switch (flag)
                    {
                        case 'E':
                            break; // extended syntax is the only kind we speak
                        case 'o':
                            options.OnlyMatching = true;
                            break;
                        case 'r':
                            options.Recursive = true;
                            break;
                        default:
                            return Fail($"invalid option -- '{flag}'");
                    }
                }
            }
        }
        if (pattern == null)
        {
            return Fail(null);
        }

        Pattern compiled;
        try
        {
            compiled = Pattern.Compile(pattern);
        }
        catch (PatternException e)
        {
            Console.Error.Write($"grep: {e.Message}\n");
            return 2;
        }

        // The matcher recurses once per character it walks over, so give it a big stack for long lines.
        var grep = new Grep(compiled, options);
        var exitCode = 2;
        var worker = new Thread(() => exitCode = grep.Run(files), 512 * 1024 * 1024);
        worker.Start();
        worker.Join();
        return exitCode;
    }

    private static int Fail(string? message)
    {
        if (message != null)
        {
            Console.Error.Write($"grep: {message}\n");
        }
        Console.Error.Write(Usage + "\n");
        return 2;
    }
}
