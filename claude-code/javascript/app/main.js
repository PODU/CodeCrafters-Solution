import { Agent, errorMessage } from "./agent.js";
import { ChatClient } from "./chat_client.js";
import { LanguageServer } from "./language_server.js";
import { Skills } from "./skills.js";
import { strip } from "./strings.js";
import { Tools } from "./tools.js";

const LSP_GUIDANCE =
  "Use LSP for code navigation. Tool positions are one-based UTF-16.\n" +
  "Edit files with Write so the language server sees changes.";

/** ./your_program.sh -p "<prompt>" */
async function main() {
  const args = process.argv.slice(2);
  if (args.length < 2 || args[0] !== "-p") {
    process.stderr.write("Usage: program -p <prompt>\n");
    process.exitCode = 1;
    return;
  }
  const prompt = args[1];

  const apiKey = process.env.OPENROUTER_API_KEY;
  const baseUrl = process.env.OPENROUTER_BASE_URL || "https://openrouter.ai/api/v1";
  if (!apiKey) {
    process.stderr.write("OPENROUTER_API_KEY is not set\n");
    process.exitCode = 1;
    return;
  }

  try {
    const workingDirectory = process.cwd();

    // Everything the model is told about up front has to be ready before the first request,
    // including the language server's configuration.
    const languageServer = await LanguageServer.connectIfAvailable();
    const skills = Skills.discover(workingDirectory);

    const systemParts = [];
    if (!skills.isEmpty()) {
      systemParts.push(skills.catalog());
    }
    if (languageServer !== null) {
      systemParts.push(LSP_GUIDANCE);
    }
    const systemPrompt = systemParts.length === 0 ? null : systemParts.join("\n\n");

    const tools = new Tools(workingDirectory, languageServer);
    const agent = new Agent(new ChatClient(baseUrl, apiKey), tools, skills, systemPrompt);
    process.stdout.write(await answer(agent, skills, prompt));
  } catch (e) {
    process.stderr.write("Error: " + errorMessage(e) + "\n");
    process.exitCode = 1;
  }
}

/**
 * A prompt starting with /name invokes skills directly. Their instructions
 * replace the prompt, one user message per skill. A forked skill runs in a
 * subagent, and its answer is the answer.
 */
async function answer(agent, skills, prompt) {
  const expansion = skills.expand(strip(prompt));
  if (expansion.skills.length === 0) {
    const messages = agent.newConversation();
    Agent.addUserMessage(messages, prompt);
    return agent.run(messages);
  }
  const first = expansion.skills[0];
  if (first.forked) {
    return agent.runSubagent(first, expansion.arguments, 1);
  }
  const messages = agent.newConversation();
  for (const skill of expansion.skills) {
    Agent.addUserMessage(messages, skill.instructions(expansion.arguments));
  }
  return agent.run(messages);
}

main();
