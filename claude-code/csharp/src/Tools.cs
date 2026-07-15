using System.Diagnostics;
using System.Globalization;
using System.Text;
using System.Text.Encodings.Web;
using System.Text.Json;
using System.Text.Json.Nodes;

/// <summary>The file and shell tools: their specifications for the model, and what they do when called.</summary>
internal sealed class Tools
{
    private const int BashTimeoutSeconds = 120;
    private const int MaxOutput = 100_000;

    /// <summary>How JSON is written everywhere: compact, with text left as it is rather than \u-escaped.</summary>
    public static readonly JsonSerializerOptions Json = new() { Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping };

    /// <summary>Files are UTF-8. Bytes that aren't, or text that can't be encoded, are an error rather than silently replaced.</summary>
    internal static readonly UTF8Encoding StrictUtf8 = new(encoderShouldEmitUTF8Identifier: false, throwOnInvalidBytes: true);

    private readonly string workingDirectory;
    private readonly LanguageServer? languageServer; // null when there's no server to keep in sync

    public Tools(string workingDirectory, LanguageServer? languageServer)
    {
        this.workingDirectory = workingDirectory;
        this.languageServer = languageServer;
    }

    public void AddSpecifications(JsonArray tools)
    {
        JsonObject read = Function(tools, "Read", "Read and return the contents of a file");
        StringProperty(read, "file_path", "Absolute path, or a path relative to the agent's current working directory.");
        Required(read, "file_path");

        JsonObject write = Function(tools, "Write", "Write content to a file");
        StringProperty(write, "file_path", "Absolute path, or a path relative to the agent's current working directory.");
        StringProperty(write, "content", "The content to write to the file");
        Required(write, "file_path", "content");

        JsonObject bash = Function(tools, "Bash", "Execute a shell command");
        StringProperty(bash, "command", "The command to execute");
        Required(bash, "command");

        if (languageServer != null)
        {
            JsonObject lsp = Function(tools, "LSP",
                "Returns raw language-server results with file URIs and zero-based UTF-16 ranges.");
            var properties = (JsonObject)lsp["properties"]!;
            properties["operation"] = new JsonObject
            {
                ["type"] = "string",
                ["enum"] = new JsonArray("goToDefinition", "findReferences"),
            };
            StringProperty(lsp, "filePath", "Absolute path, or a path relative to the agent's current working directory.");
            properties["line"] = new JsonObject
            {
                ["type"] = "integer",
                ["minimum"] = 1,
                ["description"] = "1-based line number of the symbol.",
            };
            properties["character"] = new JsonObject
            {
                ["type"] = "integer",
                ["minimum"] = 1,
                ["description"] = "1-based character offset in UTF-16 code units (same as character count for ASCII).",
            };
            Required(lsp, "operation", "filePath", "line", "character");
        }
    }

    /// <summary>Adds {"type": "function", "function": {...}} and returns its empty "parameters" schema to fill in.</summary>
    public static JsonObject Function(JsonArray tools, string name, string description)
    {
        var parameters = new JsonObject { ["type"] = "object", ["properties"] = new JsonObject() };
        tools.Add(new JsonObject
        {
            ["type"] = "function",
            ["function"] = new JsonObject
            {
                ["name"] = name,
                ["description"] = description,
                ["parameters"] = parameters,
            },
        });
        return parameters;
    }

    public static void StringProperty(JsonObject parameters, string name, string description)
    {
        ((JsonObject)parameters["properties"]!)[name] = new JsonObject { ["type"] = "string", ["description"] = description };
    }

    public static void Required(JsonObject parameters, params string[] names)
    {
        var required = new JsonArray();
        foreach (string name in names)
        {
            required.Add(name);
        }
        parameters["required"] = required;
    }

    // Null when the name isn't one of ours.
    public async Task<string?> Run(string name, JsonNode? arguments)
    {
        switch (name.ToLowerInvariant())
        {
            case "read":
                return Read(ResolvePath(arguments, "file_path"));
            case "write":
                return await Write(ResolvePath(arguments, "file_path"), Text(arguments, "content"));
            case "bash":
                return await Bash(Text(arguments, "command"));
            case "lsp":
                if (languageServer == null)
                {
                    return "Error: no language server is configured";
                }
                string operation = Text(arguments, "operation");
                string file = ResolvePath(arguments, "filePath");
                return await languageServer.Navigate(operation, file,
                    AsInt(Field(arguments, "line"), 0), AsInt(Field(arguments, "character"), 0));
            default:
                return null;
        }
    }

    /// <summary>The contents exactly as they are, so the model can quote them.</summary>
    private static string Read(string file)
    {
        try
        {
            return StrictUtf8.GetString(File.ReadAllBytes(file));
        }
        catch (Exception e) when (e is FileNotFoundException or DirectoryNotFoundException)
        {
            return "Error: file not found: " + file;
        }
    }

    private async Task<string> Write(string file, string content)
    {
        string? parent = Path.GetDirectoryName(file);
        if (!string.IsNullOrEmpty(parent))
        {
            Directory.CreateDirectory(parent);
        }
        byte[] bytes = StrictUtf8.GetBytes(content);
        await File.WriteAllBytesAsync(file, bytes);
        // The file is saved first, so the server is told about what's really on disk.
        if (languageServer != null)
        {
            await languageServer.FileWritten(file, content);
        }
        return "Wrote " + bytes.Length + " bytes to " + file;
    }

    /// <summary>Runs the command with bash in the working directory. stdout and stderr come back together.</summary>
    private async Task<string> Bash(string command)
    {
        // .NET can't point stdout and stderr at one pipe, so a first bash does it and then
        // replaces itself (same process) with "bash -c <command>". Stdin is the null device,
        // so commands can't wait on ours.
        var start = new ProcessStartInfo("bash")
        {
            WorkingDirectory = workingDirectory,
            UseShellExecute = false,
            RedirectStandardOutput = true,
        };
        start.ArgumentList.Add("-c");
        start.ArgumentList.Add("exec </dev/null 2>&1; exec bash -c \"$1\"");
        start.ArgumentList.Add("bash");
        start.ArgumentList.Add(command);

        using Process process = Process.Start(start) ?? throw new IOException("could not start bash");
        // Read concurrently, so a chatty command can't fill the pipe and stall.
        Task<byte[]> reader = ReadAll(process.StandardOutput.BaseStream);

        using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(BashTimeoutSeconds));
        try
        {
            await process.WaitForExitAsync(timeout.Token);
        }
        catch (OperationCanceledException)
        {
            try
            {
                process.Kill();
            }
            catch (InvalidOperationException)
            {
                // it exited on its own in the meantime
            }
            await Task.WhenAny(reader, Task.Delay(1000));
            string partial = reader.IsCompletedSuccessfully ? Encoding.UTF8.GetString(reader.Result) : "";
            return Truncate(partial) + "\nError: command timed out after " + BashTimeoutSeconds + " seconds";
        }
        string result = Truncate(Encoding.UTF8.GetString(await reader));
        int exitCode = process.ExitCode;
        return exitCode == 0
            ? result
            : result + (result.Length == 0 || result.EndsWith('\n') ? "" : "\n") + "Exit code: " + exitCode;
    }

    private static async Task<byte[]> ReadAll(Stream stream)
    {
        var buffer = new MemoryStream();
        try
        {
            await stream.CopyToAsync(buffer);
        }
        catch (IOException)
        {
            return []; // the process went away mid-read
        }
        return buffer.ToArray();
    }

    private static string Truncate(string output)
    {
        if (output.Length <= MaxOutput)
        {
            return output;
        }
        return output[..MaxOutput] + "\n... (output truncated, " + (output.Length - MaxOutput) + " more characters)";
    }

    /// <summary>The argument as an absolute, normalized path, resolved against the working directory.</summary>
    private string ResolvePath(JsonNode? arguments, string field)
    {
        string full = Path.GetFullPath(Path.Combine(workingDirectory, Text(arguments, field)));
        return Path.TrimEndingDirectorySeparator(full);
    }

    /// <summary>A required argument as text. Strings come as they are, anything else as its JSON.</summary>
    public static string Text(JsonNode? arguments, string field)
    {
        JsonNode? value = Field(arguments, field);
        if (value == null)
        {
            throw new ArgumentException("missing required argument: " + field);
        }
        return value.GetValueKind() == JsonValueKind.String ? value.GetValue<string>() : value.ToJsonString(Json);
    }

    // The readers below are forgiving of whatever shape the model sent.

    /// <summary>The field's value, or null when there's no such field, it's null, or node isn't an object.</summary>
    public static JsonNode? Field(JsonNode? node, string field) => node is JsonObject o ? o[field] : null;

    /// <summary>The field as text: "" when it's absent, "null" when it's null, see <see cref="AsText"/> otherwise.</summary>
    public static string FieldText(JsonNode? node, string field)
    {
        return node is JsonObject o && o.TryGetPropertyValue(field, out JsonNode? value) ? AsText(value) : "";
    }

    /// <summary>A scalar's text (null is "null"). Objects and arrays have none, so they're "".</summary>
    public static string AsText(JsonNode? node)
    {
        if (node == null)
        {
            return "null";
        }
        return node.GetValueKind() switch
        {
            JsonValueKind.String => node.GetValue<string>(),
            JsonValueKind.Number or JsonValueKind.True or JsonValueKind.False => node.ToJsonString(Json),
            _ => "",
        };
    }

    /// <summary>A number, or a string holding one, as an int. Anything else is the fallback.</summary>
    public static int AsInt(JsonNode? node, int fallback)
    {
        if (node == null)
        {
            return fallback;
        }
        switch (node.GetValueKind())
        {
            case JsonValueKind.Number:
                return ParseInt(node.ToJsonString(Json), fallback);
            case JsonValueKind.String:
                return ParseInt(node.GetValue<string>().Trim(), fallback);
            case JsonValueKind.True:
                return 1;
            case JsonValueKind.False:
                return 0;
            default:
                return fallback;
        }
    }

    private static int ParseInt(string text, int fallback)
    {
        if (long.TryParse(text, NumberStyles.AllowLeadingSign, CultureInfo.InvariantCulture, out long whole))
        {
            return unchecked((int)whole);
        }
        if (double.TryParse(text, NumberStyles.Float, CultureInfo.InvariantCulture, out double real) && !double.IsNaN(real))
        {
            return (int)Math.Clamp(Math.Truncate(real), int.MinValue, int.MaxValue);
        }
        return fallback;
    }
}
