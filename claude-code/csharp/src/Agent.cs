using System.Text;
using System.Text.Json.Nodes;

/// <summary>
/// The agent loop: send the conversation to the model, run whatever tools it
/// asks for, send back their results, and repeat until it answers in plain text.
/// </summary>
internal sealed class Agent
{
    // A safety net against a model that never stops calling tools. Real tasks need far fewer.
    private const int MaxTurns = 200;
    // Forked skills can call skills too. This stops a skill that keeps forking itself.
    private const int MaxSubagentDepth = 3;

    private readonly ChatClient chat;
    private readonly Tools tools;
    private readonly Skills skills;
    private readonly string? systemPrompt; // null when there's nothing to say beyond the tools
    private readonly JsonArray toolSpecifications = new();

    public Agent(ChatClient chat, Tools tools, Skills skills, string? systemPrompt)
    {
        this.chat = chat;
        this.tools = tools;
        this.skills = skills;
        this.systemPrompt = systemPrompt;
        tools.AddSpecifications(toolSpecifications);
        if (!skills.IsEmpty)
        {
            JsonObject skill = Tools.Function(toolSpecifications, "Skill", "Load a skill's instructions into the conversation");
            Tools.StringProperty(skill, "name", "The name of the skill to use");
            Tools.StringProperty(skill, "args", "Optional arguments for the skill");
            Tools.Required(skill, "name");
        }
    }

    public JsonArray NewConversation()
    {
        var messages = new JsonArray();
        if (systemPrompt != null)
        {
            messages.Add(new JsonObject { ["role"] = "system", ["content"] = systemPrompt });
        }
        return messages;
    }

    public static void AddUserMessage(JsonArray messages, string content)
    {
        messages.Add(new JsonObject { ["role"] = "user", ["content"] = content });
    }

    public Task<string> Run(JsonArray messages) => Run(messages, 0);

    private async Task<string> Run(JsonArray messages, int depth)
    {
        for (int turn = 0; turn < MaxTurns; turn++)
        {
            JsonObject reply = await chat.Complete(messages, toolSpecifications);
            JsonNode? toolCalls = reply["tool_calls"];

            // Keep the assistant's turn exactly as needed for the next request: its
            // text, and its tool calls, which the tool results below refer back to.
            var assistant = new JsonObject { ["role"] = "assistant" };
            messages.Add(assistant);
            JsonNode? content = reply["content"];
            assistant["content"] = content?.DeepClone();
            if (toolCalls is not JsonArray calls || calls.Count == 0)
            {
                return TextOf(content);
            }
            assistant["tool_calls"] = calls.DeepClone();

            foreach (JsonNode? call in calls)
            {
                JsonNode? function = Tools.Field(call, "function");
                string name = Tools.FieldText(function, "name");
                Console.Error.WriteLine("[tool] " + name + " " + Tools.FieldText(function, "arguments"));
                string result = await Execute(name, Tools.FieldText(function, "arguments"), depth);
                messages.Add(new JsonObject
                {
                    ["role"] = "tool",
                    ["tool_call_id"] = Tools.FieldText(call, "id"),
                    ["content"] = result,
                });
            }
        }
        throw new IOException("the model was still calling tools after " + MaxTurns + " turns");
    }

    /// <summary>
    /// Runs one tool call. Failures go back to the model as the tool's result,
    /// so it can see what went wrong and try something else.
    /// </summary>
    private async Task<string> Execute(string name, string rawArguments, int depth)
    {
        try
        {
            JsonNode? arguments = Frontmatter.IsBlank(rawArguments) ? new JsonObject() : JsonNode.Parse(rawArguments);
            if (name.Equals("Skill", StringComparison.OrdinalIgnoreCase))
            {
                return await InvokeSkill(Tools.Text(arguments, "name"), Tools.FieldText(arguments, "args"), depth);
            }
            return await tools.Run(name, arguments) ?? "Error: unknown tool " + name;
        }
        catch (Exception e)
        {
            return "Error: " + e.Message;
        }
    }

    /// <summary>
    /// The Skill tool. An ordinary skill's instructions come back as the result, and
    /// the model follows them. A forked skill runs in a subagent instead: a fresh
    /// conversation that starts from the skill's instructions alone. Only its answer
    /// comes back.
    /// </summary>
    private async Task<string> InvokeSkill(string requested, string arguments, int depth)
    {
        Skills.Skill? skill = skills.Find(requested.StartsWith('/') ? requested[1..] : requested);
        if (skill == null || !skill.ModelInvocable)
        {
            return "Error: no skill named " + requested;
        }
        if (!skill.Forked)
        {
            return skill.Instructions(arguments);
        }
        if (depth >= MaxSubagentDepth)
        {
            return "Error: skills are nested too deeply to fork another subagent";
        }
        return "Skill " + skill.Name + " ran in a separate context and returned: " + await RunSubagent(skill, arguments, depth + 1);
    }

    /// <summary>A second run of the loop with a conversation of its own. It never sees the conversation that started it.</summary>
    public Task<string> RunSubagent(Skills.Skill skill, string arguments, int depth)
    {
        JsonArray messages = NewConversation();
        AddUserMessage(messages, skill.Instructions(arguments));
        return Run(messages, depth);
    }

    /// <summary>Message content is usually a string, but may be a list of parts.</summary>
    private static string TextOf(JsonNode? content)
    {
        if (content == null)
        {
            return "";
        }
        if (content is JsonArray parts)
        {
            var text = new StringBuilder();
            foreach (JsonNode? part in parts)
            {
                text.Append(Tools.FieldText(part, "text"));
            }
            return text.ToString();
        }
        return Tools.AsText(content);
    }
}
