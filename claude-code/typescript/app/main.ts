import { Agent } from "./agent.ts";
import { ChatClient } from "./chat_client.ts";
import { messageOf } from "./json.ts";
import { LanguageServer } from "./language_server.ts";
import { Skills } from "./skills.ts";
import { strip } from "./text.ts";
import { Tools } from "./tools.ts";

const LSP_GUIDANCE =
  "Use LSP for code navigation. Tool positions are one-based UTF-16.\n" +
  "Edit files with Write so the language server sees changes.";

async function main(): Promise<void> {
  const args = process.argv.slice(2);
  if (args.length < 2 || args[0] !== "-p") {
    await write(process.stderr, "Usage: program -p <prompt>\n");
    process.exit(1);
  }
  const prompt = args[1]!;

  const apiKey = process.env.OPENROUTER_API_KEY;
  let baseUrl = process.env.OPENROUTER_BASE_URL;
  if (baseUrl === undefined || baseUrl === "") {
    baseUrl = "https://openrouter.ai/api/v1";
  }
  if (apiKey === undefined || apiKey === "") {
    await write(process.stderr, "OPENROUTER_API_KEY is not set\n");
    process.exit(1);
  }

  try {
    const cwd = process.cwd();

    // The system prompt depends on both of these, so they must be ready before the first request.
    const languageServer = await LanguageServer.connectIfAvailable();
    const skills = await Skills.discover(cwd);

    const systemParts: string[] = [];
    if (!skills.isEmpty()) {
      systemParts.push(skills.catalog());
    }
    if (languageServer !== null) {
      systemParts.push(LSP_GUIDANCE);
    }
    const systemPrompt = systemParts.length === 0 ? null : systemParts.join("\n\n");

    const tools = new Tools(cwd, languageServer);
    const agent = new Agent(new ChatClient(baseUrl, apiKey), tools, skills, systemPrompt);
    await write(process.stdout, await answer(agent, skills, prompt));
  } catch (error) {
    await write(process.stderr, "Error: " + messageOf(error) + "\n");
    process.exit(1);
  }
  // Don't hang around for anything a timed-out command left running.
  process.exit(0);
}

// A leading /name replaces the prompt with that skill's instructions (one
// user message per skill). A forked skill runs as a subagent instead.
async function answer(agent: Agent, skills: Skills, prompt: string): Promise<string> {
  const expansion = skills.expand(strip(prompt));
  const first = expansion.skills[0];
  if (first === undefined) {
    const messages = agent.newConversation();
    Agent.addUserMessage(messages, prompt);
    return agent.run(messages);
  }
  if (first.forked) {
    return agent.runSubagent(first, expansion.arguments, 1);
  }
  const messages = agent.newConversation();
  for (const skill of expansion.skills) {
    Agent.addUserMessage(messages, skill.instructions(expansion.arguments));
  }
  return agent.run(messages);
}

// Resolves once flushed, so process.exit() right after doesn't drop output.
function write(stream: NodeJS.WriteStream, text: string): Promise<void> {
  if (text.length === 0) {
    return Promise.resolve();
  }
  return new Promise((done) => stream.write(text, () => done()));
}

void main();
