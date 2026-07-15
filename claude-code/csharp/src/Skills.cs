using System.Text;
using System.Text.RegularExpressions;

/// <summary>
/// Skills: folders under .claude/skills/, each holding a SKILL.md with YAML
/// frontmatter (name, description, ...) and a body of instructions.
/// https://agentskills.io/specification
/// </summary>
internal sealed class Skills
{
    /// <summary>
    /// One skill. Folder is how the skill's files are named in messages: relative
    /// to the working directory when possible, like ".claude/skills/apple".
    /// </summary>
    public sealed record Skill(string Name, string Description, string Body, string Folder,
                               bool Forked, bool ModelInvocable)
    {
        /// <summary>The body as the model gets it: the skill's location first, so relative paths in it make sense.</summary>
        public string Instructions(string arguments)
        {
            return "Skill: " + Name + " (located at " + Folder + ")\n"
                + "Paths in the instructions below are relative to that folder.\n\n"
                + Substitute(Body, arguments);
        }
    }

    public sealed record Expansion(IReadOnlyList<Skill> Skills, string Arguments);

    /// <summary>Java's \S: anything but an ASCII space, \t, \n, \x0B, \f or \r.</summary>
    private static readonly Regex Token = new(@"[^ \t\n\x0B\f\r]+");
    private static readonly Regex Separator = new(@"[ \t\n\x0B\f\r]+");
    private static readonly Regex Placeholder = new(@"\$ARGUMENTS\[([0-9]+)]|\$ARGUMENTS|\$([0-9]+)");

    private readonly OrderedDictionary<string, Skill> byName = new(StringComparer.Ordinal);

    private Skills() { }

    /// <summary>Finds the skills under &lt;workingDirectory&gt;/.claude/skills, sorted by folder name.</summary>
    public static Skills Discover(string workingDirectory)
    {
        var skills = new Skills();
        string root = Path.Combine(workingDirectory, ".claude", "skills");
        if (!Directory.Exists(root))
        {
            return skills;
        }
        List<string> folders = Directory.EnumerateFileSystemEntries(root)
            .Where(folder => File.Exists(Path.Combine(folder, "SKILL.md")))
            .Order(StringComparer.Ordinal)
            .ToList();
        foreach (string folder in folders)
        {
            string text = Tools.StrictUtf8.GetString(File.ReadAllBytes(Path.Combine(folder, "SKILL.md")));
            Frontmatter parsed = Frontmatter.Parse(text);
            // The standard says name must match the folder. If they disagree, the folder wins,
            // since that's what a /command refers to.
            string name = Path.GetFileName(folder);
            string description = parsed.Fields.GetValueOrDefault("description", "");
            bool forked = string.Equals("fork", parsed.Fields.GetValueOrDefault("context"), StringComparison.OrdinalIgnoreCase);
            bool modelInvocable = !string.Equals("true", parsed.Fields.GetValueOrDefault("disable-model-invocation"),
                StringComparison.OrdinalIgnoreCase);
            string location = Path.GetRelativePath(workingDirectory, folder).Replace('\\', '/');
            skills.byName[name] = new Skill(name, description, parsed.Body, location, forked, modelInvocable);
        }
        return skills;
    }

    public bool IsEmpty => byName.Count == 0;

    public Skill? Find(string name) => byName.GetValueOrDefault(name);

    /// <summary>The catalog for the system prompt: names and descriptions only, never the bodies.</summary>
    public string Catalog()
    {
        var text = new StringBuilder("You have access to the following skills:\n\n");
        foreach (Skill skill in byName.Values)
        {
            if (skill.ModelInvocable)
            {
                text.Append("- ").Append(skill.Name).Append(": ").Append(skill.Description).Append('\n');
            }
        }
        text.Append("\nIf a skill matches the user's request, call the Skill tool with its name\n")
            .Append("and follow the instructions it returns.");
        return text.ToString();
    }

    /// <summary>
    /// Expands "/apple /grape 4127". Every leading token naming a skill is expanded.
    /// The first token that doesn't, and everything after it, is the argument text
    /// for all of them. A forked skill runs on its own, so it only expands as the
    /// first and only skill.
    /// </summary>
    public Expansion Expand(string prompt)
    {
        var expanded = new List<Skill>();
        int argumentsStart = prompt.Length;
        foreach (Match token in Token.Matches(prompt))
        {
            string word = token.Value;
            Skill? skill = word.StartsWith('/') ? byName.GetValueOrDefault(word[1..]) : null;
            bool stacksWithPrevious = expanded.Count == 0 || (skill != null && !skill.Forked && !expanded[0].Forked);
            if (skill == null || !stacksWithPrevious)
            {
                argumentsStart = token.Index;
                break;
            }
            expanded.Add(skill);
        }
        return new Expansion(expanded, expanded.Count == 0 ? prompt : Frontmatter.Strip(prompt[argumentsStart..]));
    }

    /// <summary>
    /// Fills in $ARGUMENTS (the whole argument text), and $ARGUMENTS[n] or $n (one
    /// whitespace-separated argument, counting from 0). Missing ones become "".
    /// A body without placeholders still sees its arguments, appended at the end,
    /// as Claude Code does.
    /// </summary>
    public static string Substitute(string body, string arguments)
    {
        string[] words = Frontmatter.IsBlank(arguments) ? [] : Separator.Split(Frontmatter.Strip(arguments));
        if (!Placeholder.IsMatch(body))
        {
            return Frontmatter.IsBlank(arguments) ? body : body + "\n\nARGUMENTS: " + arguments;
        }
        return Placeholder.Replace(body, placeholder =>
        {
            Group group = placeholder.Groups[1].Success ? placeholder.Groups[1] : placeholder.Groups[2];
            if (!group.Success)
            {
                return arguments;
            }
            int n = group.Value.Length > 6 ? int.MaxValue : int.Parse(group.Value);
            return n < words.Length ? words[n] : "";
        });
    }
}
