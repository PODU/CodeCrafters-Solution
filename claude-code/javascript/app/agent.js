import { asText, isObject, path, text } from "./json.js";
import { functionSpec, stringProperty } from "./tools.js";
import { isBlank } from "./strings.js";

/** A safety net against a model that never stops calling tools. Real tasks need far fewer. */
const MAX_TURNS = 200;
/** Forked skills can call skills too. This stops a skill that keeps forking itself. */
const MAX_SUBAGENT_DEPTH = 3;

/**
 * The agent loop: send the conversation to the model, run whatever tools it
 * asks for, send back their results, and repeat until it answers in plain text.
 */
export class Agent {
  /**
   * @param {import("./chat_client.js").ChatClient} chat
   * @param {import("./tools.js").Tools} tools
   * @param {import("./skills.js").Skills} skills
   * @param {string | null} systemPrompt null when there's nothing to say beyond the tools
   */
  constructor(chat, tools, skills, systemPrompt) {
    this.chat = chat;
    this.tools = tools;
    this.skills = skills;
    this.systemPrompt = systemPrompt;
    this.toolSpecifications = tools.specifications();
    if (!skills.isEmpty()) {
      this.toolSpecifications.push(
        functionSpec(
          "Skill",
          "Load a skill's instructions into the conversation",
          {
            name: stringProperty("The name of the skill to use"),
            args: stringProperty("Optional arguments for the skill"),
          },
          ["name"],
        ),
      );
    }
  }

  newConversation() {
    const messages = [];
    if (this.systemPrompt !== null) {
      messages.push({ role: "system", content: this.systemPrompt });
    }
    return messages;
  }

  static addUserMessage(messages, content) {
    messages.push({ role: "user", content });
  }

  /** Runs the loop over a conversation and returns the model's final answer. */
  async run(messages, depth = 0) {
    for (let turn = 0; turn < MAX_TURNS; turn++) {
      const reply = await this.chat.complete(messages, this.toolSpecifications);
      const toolCalls = path(reply, "tool_calls");

      // Keep the assistant's turn exactly as needed for the next request: its
      // text, and its tool calls, which the tool results below refer back to.
      const assistant = { role: "assistant", content: Object.hasOwn(reply, "content") ? reply.content : null };
      messages.push(assistant);
      if (!Array.isArray(toolCalls) || toolCalls.length === 0) {
        return textOf(reply.content);
      }
      assistant.tool_calls = toolCalls;

      for (const call of toolCalls) {
        const fn = path(call, "function");
        const name = asText(path(fn, "name"));
        process.stderr.write("[tool] " + name + " " + asText(path(fn, "arguments")) + "\n");
        const result = await this.execute(name, asText(path(fn, "arguments"), ""), depth);
        messages.push({
          role: "tool",
          tool_call_id: asText(path(call, "id")),
          content: result,
        });
      }
    }
    throw new Error("the model was still calling tools after " + MAX_TURNS + " turns");
  }

  /**
   * Runs one tool call. Failures go back to the model as the tool's result,
   * so it can see what went wrong and try something else.
   */
  async execute(name, rawArguments, depth) {
    try {
      const parsed = isBlank(rawArguments) ? {} : JSON.parse(rawArguments);
      const args = isObject(parsed) ? parsed : {};
      if (name.toLowerCase() === "skill") {
        return await this.invokeSkill(text(args, "name"), asText(path(args, "args"), ""), depth);
      }
      const result = await this.tools.run(name, args);
      return result !== null ? result : "Error: unknown tool " + name;
    } catch (e) {
      return "Error: " + errorMessage(e);
    }
  }

  /**
   * The Skill tool. An ordinary skill's instructions come back as the result, and
   * the model follows them. A forked skill runs in a subagent instead: a fresh
   * conversation that starts from the skill's instructions alone. Only its answer
   * comes back.
   */
  async invokeSkill(requested, args, depth) {
    const skill = this.skills.find(requested.startsWith("/") ? requested.substring(1) : requested);
    if (skill === null || !skill.modelInvocable) {
      return "Error: no skill named " + requested;
    }
    if (!skill.forked) {
      return skill.instructions(args);
    }
    if (depth >= MAX_SUBAGENT_DEPTH) {
      return "Error: skills are nested too deeply to fork another subagent";
    }
    return (
      "Skill " + skill.name + " ran in a separate context and returned: " +
      (await this.runSubagent(skill, args, depth + 1))
    );
  }

  /** A second run of the loop with a conversation of its own. It never sees the conversation that started it. */
  async runSubagent(skill, args, depth) {
    const messages = this.newConversation();
    Agent.addUserMessage(messages, skill.instructions(args));
    return this.run(messages, depth);
  }
}

/** Message content is usually a string, but may be a list of parts. */
function textOf(content) {
  if (content === undefined || content === null) {
    return "";
  }
  if (Array.isArray(content)) {
    return content.map((part) => asText(path(part, "text"), "")).join("");
  }
  return asText(content);
}

/** An error's message, or the thrown value itself when it isn't an Error. */
export function errorMessage(e) {
  return e instanceof Error ? e.message : String(e);
}
