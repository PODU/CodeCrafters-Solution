import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import com.fasterxml.jackson.databind.node.ArrayNode;
import com.fasterxml.jackson.databind.node.ObjectNode;

import java.io.IOException;

/**
 * The agent loop: send the conversation to the model, run whatever tools it
 * asks for, send back their results, and repeat until it answers in plain text.
 */
final class Agent {
    /** A safety net against a model that never stops calling tools. Real tasks need far fewer. */
    private static final int MAX_TURNS = 200;
    /** Forked skills can call skills too. This stops a skill that keeps forking itself. */
    private static final int MAX_SUBAGENT_DEPTH = 3;

    private final ObjectMapper json;
    private final ChatClient chat;
    private final Tools tools;
    private final Skills skills;
    private final String systemPrompt; // null when there's nothing to say beyond the tools
    private final ArrayNode toolSpecs;

    Agent(ObjectMapper json, ChatClient chat, Tools tools, Skills skills, String systemPrompt) {
        this.json = json;
        this.chat = chat;
        this.tools = tools;
        this.skills = skills;
        this.systemPrompt = systemPrompt;
        this.toolSpecs = json.createArrayNode();
        tools.addSpecifications(toolSpecs);
        if (!skills.isEmpty()) {
            ObjectNode skill = Tools.function(toolSpecs, "Skill", "Load a skill's instructions into the conversation");
            Tools.stringProperty(skill, "name", "The name of the skill to use");
            Tools.stringProperty(skill, "args", "Optional arguments for the skill");
            Tools.required(skill, "name");
        }
    }

    ArrayNode newConversation() {
        ArrayNode messages = json.createArrayNode();
        if (systemPrompt != null) {
            messages.addObject().put("role", "system").put("content", systemPrompt);
        }
        return messages;
    }

    static void addUserMessage(ArrayNode messages, String content) {
        messages.addObject().put("role", "user").put("content", content);
    }

    String run(ArrayNode messages) throws IOException, InterruptedException {
        return run(messages, 0);
    }

    private String run(ArrayNode messages, int depth) throws IOException, InterruptedException {
        for (int turn = 0; turn < MAX_TURNS; turn++) {
            JsonNode reply = chat.complete(messages, toolSpecs);
            JsonNode toolCalls = reply.path("tool_calls");

            // Keep the assistant's turn exactly as needed for the next request: its
            // text, and its tool calls, which the tool results below refer back to.
            ObjectNode assistant = messages.addObject().put("role", "assistant");
            assistant.set("content", reply.has("content") ? reply.get("content") : json.nullNode());
            if (!toolCalls.isArray() || toolCalls.isEmpty()) {
                return textOf(reply.get("content"));
            }
            assistant.set("tool_calls", toolCalls);

            for (JsonNode call : toolCalls) {
                String name = call.path("function").path("name").asText();
                System.err.println("[tool] " + name + " " + call.path("function").path("arguments").asText());
                String result = execute(name, call.path("function").path("arguments").asText(""), depth);
                messages.addObject()
                        .put("role", "tool")
                        .put("tool_call_id", call.path("id").asText())
                        .put("content", result);
            }
        }
        throw new IOException("the model was still calling tools after " + MAX_TURNS + " turns");
    }

    /**
     * Runs one tool call. Failures go back to the model as the tool's result,
     * so it can see what went wrong and try something else.
     */
    private String execute(String name, String rawArgs, int depth) {
        try {
            JsonNode arguments = rawArgs.isBlank() ? json.createObjectNode() : json.readTree(rawArgs);
            if (name.equalsIgnoreCase("Skill")) {
                return invokeSkill(Tools.text(arguments, "name"), arguments.path("args").asText(""), depth);
            }
            String result = tools.run(name, arguments);
            return result != null ? result : "Error: unknown tool " + name;
        } catch (Exception e) {
            return "Error: " + (e.getMessage() == null ? e.toString() : e.getMessage());
        }
    }

    /**
     * The Skill tool. An ordinary skill's instructions come back as the result, and
     * the model follows them. A forked skill runs in a subagent instead: a fresh
     * conversation that starts from the skill's instructions alone. Only its answer
     * comes back.
     */
    private String invokeSkill(String requested, String arguments, int depth) throws IOException, InterruptedException {
        Skills.Skill skill = skills.find(requested.startsWith("/") ? requested.substring(1) : requested);
        if (skill == null || !skill.modelInvocable()) {
            return "Error: no skill named " + requested;
        }
        if (!skill.forked()) {
            return skill.instructions(arguments);
        }
        if (depth >= MAX_SUBAGENT_DEPTH) {
            return "Error: skills are nested too deeply to fork another subagent";
        }
        return "Skill " + skill.name() + " ran in a separate context and returned: " + runSubagent(skill, arguments, depth + 1);
    }

    /** A second run of the loop with a conversation of its own. It never sees the conversation that started it. */
    String runSubagent(Skills.Skill skill, String arguments, int depth) throws IOException, InterruptedException {
        ArrayNode messages = newConversation();
        addUserMessage(messages, skill.instructions(arguments));
        return run(messages, depth);
    }

    /** Message content is usually a string, but may be a list of parts. */
    private static String textOf(JsonNode content) {
        if (content == null || content.isNull()) {
            return "";
        }
        if (content.isArray()) {
            StringBuilder text = new StringBuilder();
            for (JsonNode part : content) {
                text.append(part.path("text").asText(""));
            }
            return text.toString();
        }
        return content.asText();
    }
}
