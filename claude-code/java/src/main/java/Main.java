import com.fasterxml.jackson.databind.ObjectMapper;
import com.fasterxml.jackson.databind.node.ArrayNode;

import java.io.PrintStream;
import java.nio.charset.StandardCharsets;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.List;

public class Main {
    private static final String LSP_GUIDANCE = """
            Use LSP for code navigation. Tool positions are one-based UTF-16.
            Edit files with Write so the language server sees changes.""";

    /** ./your_program.sh -p "<prompt>" */
    public static void main(String[] args) {
        if (args.length < 2 || !"-p".equals(args[0])) {
            System.err.println("Usage: program -p <prompt>");
            System.exit(1);
        }
        String prompt = args[1];

        String apiKey = System.getenv("OPENROUTER_API_KEY");
        String baseUrl = System.getenv("OPENROUTER_BASE_URL");
        if (baseUrl == null || baseUrl.isEmpty()) {
            baseUrl = "https://openrouter.ai/api/v1";
        }
        if (apiKey == null || apiKey.isEmpty()) {
            System.err.println("OPENROUTER_API_KEY is not set");
            System.exit(1);
        }

        PrintStream out = new PrintStream(System.out, true, StandardCharsets.UTF_8);
        try {
            ObjectMapper json = new ObjectMapper();
            Path workingDirectory = Path.of("").toAbsolutePath();

            // Everything the model is told about up front has to be ready before the first request,
            // including the language server's configuration.
            LanguageServer languageServer = LanguageServer.connectIfAvailable(json);
            Skills skills = Skills.discover(workingDirectory);

            List<String> systemParts = new ArrayList<>();
            if (!skills.isEmpty()) {
                systemParts.add(skills.catalog());
            }
            if (languageServer != null) {
                systemParts.add(LSP_GUIDANCE);
            }
            String systemPrompt = systemParts.isEmpty() ? null : String.join("\n\n", systemParts);

            Tools tools = new Tools(workingDirectory, languageServer);
            Agent agent = new Agent(json, new ChatClient(json, baseUrl, apiKey), tools, skills, systemPrompt);
            out.print(answer(agent, skills, prompt));
            out.flush();
        } catch (Exception e) {
            out.flush();
            System.err.println("Error: " + (e.getMessage() == null ? e.toString() : e.getMessage()));
            System.exit(1);
        }
    }

    /**
     * A prompt starting with /name invokes skills directly. Their instructions
     * replace the prompt, one user message per skill. A forked skill runs in a
     * subagent, and its answer is the answer.
     */
    private static String answer(Agent agent, Skills skills, String prompt) throws Exception {
        Skills.Expansion expansion = skills.expand(prompt.strip());
        if (expansion.skills().isEmpty()) {
            ArrayNode messages = agent.newConversation();
            Agent.addUserMessage(messages, prompt);
            return agent.run(messages);
        }
        Skills.Skill first = expansion.skills().getFirst();
        if (first.forked()) {
            return agent.runSubagent(first, expansion.arguments(), 1);
        }
        ArrayNode messages = agent.newConversation();
        for (Skills.Skill skill : expansion.skills()) {
            Agent.addUserMessage(messages, skill.instructions(expansion.arguments()));
        }
        return agent.run(messages);
    }
}
