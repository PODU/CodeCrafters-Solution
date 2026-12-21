import type { ChatClient } from "./chat_client.ts";
import { asText, field, messageOf, type Json, type JsonObject } from "./json.ts";
import type { Skill, Skills } from "./skills.ts";
import { addFunction, required, stringProperty, text, type Tools } from "./tools.ts";
import { isBlank } from "./text.ts";

// Safety net in case the model never stops calling tools.
const MAX_TURNS = 200;
// Forked skills can fork again; stop runaway recursion.
const MAX_SUBAGENT_DEPTH = 3;

export class Agent {
  private readonly toolSpecifications: JsonObject[] = [];

  constructor(
    private readonly chat: ChatClient,
    private readonly tools: Tools,
    private readonly skills: Skills,
    private readonly systemPrompt: string | null, // null when there's nothing to say beyond the tools
  ) {
    tools.addSpecifications(this.toolSpecifications);
    if (!skills.isEmpty()) {
      const skill = addFunction(this.toolSpecifications, "Skill", "Load a skill's instructions into the conversation");
      stringProperty(skill, "name", "The name of the skill to use");
      stringProperty(skill, "args", "Optional arguments for the skill");
      required(skill, "name");
    }
  }

  newConversation(): JsonObject[] {
    const messages: JsonObject[] = [];
    if (this.systemPrompt !== null) {
      messages.push({ role: "system", content: this.systemPrompt });
    }
    return messages;
  }

  static addUserMessage(messages: JsonObject[], content: string): void {
    messages.push({ role: "user", content });
  }

  run(messages: JsonObject[]): Promise<string> {
    return this.loop(messages, 0);
  }

  private async loop(messages: JsonObject[], depth: number): Promise<string> {
    for (let turn = 0; turn < MAX_TURNS; turn++) {
      const reply = await this.chat.complete(messages, this.toolSpecifications);
      const toolCalls = field(reply, "tool_calls");

      // The tool results below refer back to these tool_calls by id.
      const assistant: JsonObject = { role: "assistant", content: field(reply, "content") ?? null };
      messages.push(assistant);
      if (!Array.isArray(toolCalls) || toolCalls.length === 0) {
        return textOf(field(reply, "content"));
      }
      assistant.tool_calls = toolCalls;

      for (const call of toolCalls) {
        const fn = field(call, "function");
        const name = asText(field(fn, "name"));
        process.stderr.write("[tool] " + name + " " + asText(field(fn, "arguments")) + "\n");
        const result = await this.execute(name, asText(field(fn, "arguments"), ""), depth);
        messages.push({ role: "tool", tool_call_id: asText(field(call, "id")), content: result });
      }
    }
    throw new Error("the model was still calling tools after " + MAX_TURNS + " turns");
  }

  // Errors are returned to the model as the tool result so it can recover.
  private async execute(name: string, rawArgs: string, depth: number): Promise<string> {
    try {
      const args: Json = isBlank(rawArgs) ? {} : (JSON.parse(rawArgs) as Json);
      if (name.toLowerCase() === "skill") {
        return await this.invokeSkill(text(args, "name"), asText(field(args, "args"), ""), depth);
      }
      const result = await this.tools.run(name, args);
      return result ?? "Error: unknown tool " + name;
    } catch (error) {
      return "Error: " + messageOf(error);
    }
  }

  // Normal skills hand their instructions back to the model. Forked skills run
  // in a fresh subagent conversation and only the final answer comes back.
  private async invokeSkill(requested: string, args: string, depth: number): Promise<string> {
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
    return "Skill " + skill.name + " ran in a separate context and returned: " + (await this.runSubagent(skill, args, depth + 1));
  }

  runSubagent(skill: Skill, args: string, depth: number): Promise<string> {
    const messages = this.newConversation();
    Agent.addUserMessage(messages, skill.instructions(args));
    return this.loop(messages, depth);
  }
}

// Content is usually a string but can be a list of parts.
function textOf(content: Json | undefined): string {
  if (content === undefined || content === null) {
    return "";
  }
  if (Array.isArray(content)) {
    return content.map((part) => asText(field(part, "text"), "")).join("");
  }
  return asText(content);
}
