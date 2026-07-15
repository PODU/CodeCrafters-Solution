using System.Text;
using System.Text.Json.Nodes;

/// <summary>
/// Code navigation through the course's language server, using the supplied
/// LSPClient for transport. This class owns the document messages: which files
/// the server has open, and at which version.
/// </summary>
internal sealed class LanguageServer
{
    private readonly LSPClient client;
    /// <summary>".py" -> "python", from the server's configuration.</summary>
    private readonly Dictionary<string, string> extensionToLanguage = new();
    /// <summary>The version last sent for each open document, keyed by URI.</summary>
    private readonly Dictionary<string, int> openDocuments = new();

    private LanguageServer(LSPClient client, JsonNode? configuration)
    {
        this.client = client;
        if (Tools.Field(configuration, "extensionToLanguage") is JsonObject mapping)
        {
            foreach (KeyValuePair<string, JsonNode?> entry in mapping)
            {
                extensionToLanguage[entry.Key] = Tools.AsText(entry.Value);
            }
        }
    }

    /// <summary>Connects when the course transport is available (CODECRAFTERS_LSP_URL is set), otherwise returns null.</summary>
    public static async Task<LanguageServer?> ConnectIfAvailable()
    {
        if (Environment.GetEnvironmentVariable("CODECRAFTERS_LSP_URL") == null)
        {
            return null;
        }
        var client = new LSPClient();
        string configuration = await client.Call("configuration", "{}");
        return new LanguageServer(client, Frontmatter.IsBlank(configuration) ? null : JsonNode.Parse(configuration));
    }

    /// <summary>
    /// Runs a definition or references lookup. line and character are one-based,
    /// as the tool advertises them; the protocol counts from zero. The server's
    /// answer is returned as it came, so the model sees the real URIs and ranges.
    /// </summary>
    public async Task<string> Navigate(string operation, string file, int line, int character)
    {
        string method = operation switch
        {
            "goToDefinition" => "textDocument/definition",
            "findReferences" => "textDocument/references",
            _ => throw new ArgumentException("unknown LSP operation: " + operation),
        };
        if (line < 1 || character < 1)
        {
            throw new ArgumentException("line and character are one-based, so both must be at least 1");
        }
        string uri = await EnsureOpen(file);

        var parameters = new JsonObject
        {
            ["textDocument"] = new JsonObject { ["uri"] = uri },
            ["position"] = new JsonObject { ["line"] = line - 1, ["character"] = character - 1 },
        };
        if (method == "textDocument/references")
        {
            // Include the definition itself, so the model sees every place that names the symbol.
            parameters["context"] = new JsonObject { ["includeDeclaration"] = true };
        }
        return await client.Call("request", Message(method, parameters));
    }

    /// <summary>
    /// Tells the server a file changed on disk after a Write, so later lookups see
    /// the new code. Open documents get didChange with the next version; others are
    /// opened now with their new contents. Files the server doesn't handle are skipped.
    /// </summary>
    public async Task FileWritten(string file, string contents)
    {
        string? language = LanguageOf(file);
        if (language == null)
        {
            return;
        }
        string uri = FileUri(file);
        if (!openDocuments.TryGetValue(uri, out int version))
        {
            await Open(uri, language, contents);
            return;
        }
        var parameters = new JsonObject
        {
            ["textDocument"] = new JsonObject { ["uri"] = uri, ["version"] = version + 1 },
            // Full synchronization: the whole new text, with no range.
            ["contentChanges"] = new JsonArray(new JsonObject { ["text"] = contents }),
        };
        await client.Call("notify", Message("textDocument/didChange", parameters));
        openDocuments[uri] = version + 1;
    }

    /// <summary>Sends didOpen with the file's current contents unless the server already has it. Returns its URI.</summary>
    private async Task<string> EnsureOpen(string file)
    {
        string uri = FileUri(file);
        if (!openDocuments.ContainsKey(uri))
        {
            string language = LanguageOf(file)
                ?? throw new ArgumentException("the language server doesn't handle " + Path.GetFileName(file));
            await Open(uri, language, Tools.StrictUtf8.GetString(await File.ReadAllBytesAsync(file)));
        }
        return uri;
    }

    private async Task Open(string uri, string language, string text)
    {
        var parameters = new JsonObject
        {
            ["textDocument"] = new JsonObject
            {
                ["uri"] = uri,
                ["languageId"] = language,
                ["version"] = 1,
                ["text"] = text,
            },
        };
        await client.Call("notify", Message("textDocument/didOpen", parameters));
        openDocuments[uri] = 1; // only once the server has really received it
    }

    private string? LanguageOf(string file)
    {
        string name = Path.GetFileName(file);
        int dot = name.LastIndexOf('.');
        return dot < 0 ? null : extensionToLanguage.GetValueOrDefault(name[dot..]);
    }

    private static string Message(string method, JsonObject parameters)
    {
        return new JsonObject { ["method"] = method, ["params"] = parameters }.ToJsonString(Tools.Json);
    }

    /// <summary>
    /// The file's URI exactly as Java's Path.toUri() writes it: "file://" and the
    /// absolute path, with every byte outside the URI path characters percent-encoded
    /// (upper-case hex), and a trailing "/" for a directory.
    /// </summary>
    private static string FileUri(string file)
    {
        string path = file.Replace('\\', '/');
        var uri = new StringBuilder("file://");
        if (!path.StartsWith('/'))
        {
            uri.Append('/'); // a Windows drive path, file:///C:/...
        }
        foreach (byte b in Encoding.UTF8.GetBytes(path))
        {
            char c = (char)b;
            if (b < 0x80 && (char.IsAsciiLetterOrDigit(c) || "-_.!~*'()".Contains(c) || ":@&=+$,".Contains(c) || ";/".Contains(c)))
            {
                uri.Append(c);
            }
            else
            {
                uri.Append('%').Append(b.ToString("X2"));
            }
        }
        if (Directory.Exists(file) && uri[^1] != '/')
        {
            uri.Append('/');
        }
        return uri.ToString();
    }
}
