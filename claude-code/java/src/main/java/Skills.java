import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.regex.Matcher;
import java.util.regex.Pattern;
import java.util.stream.Stream;

/**
 * Skills: folders under .claude/skills/, each holding a SKILL.md with YAML
 * frontmatter (name, description, ...) and a body of instructions.
 * https://agentskills.io/specification
 */
final class Skills {
    /**
     * One skill. folder is how the skill's files are named in messages: relative
     * to the working directory when possible, like ".claude/skills/apple".
     */
    record Skill(String name, String description, String body, String folder,
                 boolean forked, boolean modelInvocable) {

        /** The body as the model gets it: the skill's location first, so relative paths in it make sense. */
        String instructions(String arguments) {
            return "Skill: " + name + " (located at " + folder + ")\n"
                    + "Paths in the instructions below are relative to that folder.\n\n"
                    + substitute(body, arguments);
        }
    }

    record Expansion(List<Skill> skills, String arguments) { }

    private final Map<String, Skill> byName = new LinkedHashMap<>();

    private Skills() { }

    /** Finds the skills under <workingDirectory>/.claude/skills, sorted by folder name. */
    static Skills discover(Path workingDirectory) throws IOException {
        Skills skills = new Skills();
        Path root = workingDirectory.resolve(".claude").resolve("skills");
        if (!Files.isDirectory(root)) {
            return skills;
        }
        List<Path> folders;
        try (Stream<Path> listing = Files.list(root)) {
            folders = listing.filter(folder -> Files.isRegularFile(folder.resolve("SKILL.md"))).sorted().toList();
        }
        for (Path folder : folders) {
            String text = Files.readString(folder.resolve("SKILL.md"), StandardCharsets.UTF_8);
            Frontmatter parsed = Frontmatter.parse(text);
            // The standard says name must match the folder. If they disagree, the folder wins,
            // since that's what a /command refers to.
            String name = folder.getFileName().toString();
            String description = parsed.fields().getOrDefault("description", "");
            boolean forked = "fork".equalsIgnoreCase(parsed.fields().get("context"));
            boolean modelInvocable = !"true".equalsIgnoreCase(parsed.fields().get("disable-model-invocation"));
            String location = folder.startsWith(workingDirectory)
                    ? workingDirectory.relativize(folder).toString().replace('\\', '/')
                    : folder.toString();
            skills.byName.put(name, new Skill(name, description, parsed.body(), location, forked, modelInvocable));
        }
        return skills;
    }

    boolean isEmpty() {
        return byName.isEmpty();
    }

    Skill find(String name) {
        return byName.get(name);
    }

    /** The catalog for the system prompt: names and descriptions only, never the bodies. */
    String catalog() {
        StringBuilder text = new StringBuilder("You have access to the following skills:\n\n");
        for (Skill skill : byName.values()) {
            if (skill.modelInvocable()) {
                text.append("- ").append(skill.name()).append(": ").append(skill.description()).append('\n');
            }
        }
        text.append("\nIf a skill matches the user's request, call the Skill tool with its name\n")
                .append("and follow the instructions it returns.");
        return text.toString();
    }

    /**
     * Expands "/apple /grape 4127". Every leading token naming a skill is expanded.
     * The first token that doesn't, and everything after it, is the argument text
     * for all of them. A forked skill runs on its own, so it only expands as the
     * first and only skill.
     */
    Expansion expand(String prompt) {
        List<Skill> expanded = new ArrayList<>();
        Matcher token = Pattern.compile("\\S+").matcher(prompt);
        int argumentsStart = prompt.length();
        while (token.find()) {
            String word = token.group();
            Skill skill = word.startsWith("/") ? byName.get(word.substring(1)) : null;
            boolean stacksWithPrevious = expanded.isEmpty() || (skill != null && !skill.forked() && !expanded.getFirst().forked());
            if (skill == null || !stacksWithPrevious) {
                argumentsStart = token.start();
                break;
            }
            expanded.add(skill);
        }
        return new Expansion(expanded, expanded.isEmpty() ? prompt : prompt.substring(argumentsStart).strip());
    }

    private static final Pattern PLACEHOLDER = Pattern.compile("\\$ARGUMENTS\\[(\\d+)]|\\$ARGUMENTS|\\$(\\d+)");

    /**
     * Fills in $ARGUMENTS (the whole argument text), and $ARGUMENTS[n] or $n (one
     * whitespace-separated argument, counting from 0). Missing ones become "".
     * A body without placeholders still sees its arguments, appended at the end,
     * as Claude Code does.
     */
    static String substitute(String body, String arguments) {
        String[] words = arguments.isBlank() ? new String[0] : arguments.strip().split("\\s+");
        Matcher placeholder = PLACEHOLDER.matcher(body);
        if (!placeholder.find()) {
            return arguments.isBlank() ? body : body + "\n\nARGUMENTS: " + arguments;
        }
        placeholder.reset();
        StringBuilder out = new StringBuilder();
        while (placeholder.find()) {
            String index = placeholder.group(1) != null ? placeholder.group(1) : placeholder.group(2);
            String value;
            if (index == null) {
                value = arguments;
            } else {
                int n = index.length() > 6 ? Integer.MAX_VALUE : Integer.parseInt(index);
                value = n < words.length ? words[n] : "";
            }
            placeholder.appendReplacement(out, Matcher.quoteReplacement(value));
        }
        placeholder.appendTail(out);
        return out.toString();
    }
}
