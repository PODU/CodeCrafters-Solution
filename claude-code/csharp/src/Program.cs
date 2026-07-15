using System.Text;
using System.Text.Json.Nodes;

/// <summary>The entry point: ./your_program.sh -p "&lt;prompt&gt;"</summary>
internal static class Program
{
    private const string LspGuidance =
        "Use LSP for code navigation. Tool positions are one-based UTF-16.\n"
        + "Edit files with Write so the language server sees changes.";

    private static readonly UTF8Encoding Utf8 = new(encoderShouldEmitUTF8Identifier: false);

    public static async Task<int> Main(string[] args)
    {
        // Both streams carry UTF-8, whatever the console's code page is.
        Console.SetError(new StreamWriter(Console.OpenStandardError(), Utf8) { AutoFlush = true });

        if (args.Length < 2 || args[0] != "-p")
        {
            Console.Error.WriteLine("Usage: program -p <prompt>");
            return 1;
        }
        string prompt = args[1];

        string? apiKey = Environment.GetEnvironmentVariable("OPENROUTER_API_KEY");
        string? baseUrl = Environment.GetEnvironmentVariable("OPENROUTER_BASE_URL");
        if (string.IsNullOrEmpty(baseUrl))
        {
            baseUrl = "https://openrouter.ai/api/v1";
        }
        if (string.IsNullOrEmpty(apiKey))
        {
            Console.Error.WriteLine("OPENROUTER_API_KEY is not set");
            return 1;
        }

        var output = new StreamWriter(Console.OpenStandardOutput(), Utf8) { AutoFlush = true };
        try
        {
            string workingDirectory = Path.GetFullPath(Directory.GetCurrentDirectory());

            // Everything the model is told about up front has to be ready before the first request,
            // including the language server's configuration.
            LanguageServer? languageServer = await LanguageServer.ConnectIfAvailable();
            Skills skills = Skills.Discover(workingDirectory);

            var systemParts = new List<string>();
            if (!skills.IsEmpty)
            {
                systemParts.Add(skills.Catalog());
            }
            if (languageServer != null)
            {
                systemParts.Add(LspGuidance);
            }
            string? systemPrompt = systemParts.Count == 0 ? null : string.Join("\n\n", systemParts);

            var tools = new Tools(workingDirectory, languageServer);
            var agent = new Agent(new ChatClient(baseUrl, apiKey), tools, skills, systemPrompt);
            output.Write(await Answer(agent, skills, prompt));
            output.Flush();
        }
        catch (Exception e)
        {
            output.Flush();
            Console.Error.WriteLine("Error: " + e.Message);
            return 1;
        }
        return 0;
    }

    /// <summary>
    /// A prompt starting with /name invokes skills directly. Their instructions
    /// replace the prompt, one user message per skill. A forked skill runs in a
    /// subagent, and its answer is the answer.
    /// </summary>
    private static async Task<string> Answer(Agent agent, Skills skills, string prompt)
    {
        Skills.Expansion expansion = skills.Expand(Frontmatter.Strip(prompt));
        if (expansion.Skills.Count == 0)
        {
            JsonArray conversation = agent.NewConversation();
            Agent.AddUserMessage(conversation, prompt);
            return await agent.Run(conversation);
        }
        Skills.Skill first = expansion.Skills[0];
        if (first.Forked)
        {
            return await agent.RunSubagent(first, expansion.Arguments, 1);
        }
        JsonArray messages = agent.NewConversation();
        foreach (Skills.Skill skill in expansion.Skills)
        {
            Agent.AddUserMessage(messages, skill.Instructions(expansion.Arguments));
        }
        return await agent.Run(messages);
    }
}
