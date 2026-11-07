import os
import sys

from app.agent import Agent, error_message
from app.chat_client import ChatClient
from app.frontmatter import strip
from app.language_server import LanguageServer
from app.skills import Skills
from app.tools import Tools

LSP_GUIDANCE = (
    "Use LSP for code navigation. Tool positions are one-based UTF-16.\n"
    "Edit files with Write so the language server sees changes."
)


def main():
    args = sys.argv[1:]
    if len(args) < 2 or args[0] != "-p":
        print("Usage: program -p <prompt>", file=sys.stderr)
        sys.exit(1)
    prompt = args[1]

    api_key = os.environ.get("OPENROUTER_API_KEY")
    base_url = os.environ.get("OPENROUTER_BASE_URL")
    if not base_url:
        base_url = "https://openrouter.ai/api/v1"
    if not api_key:
        print("OPENROUTER_API_KEY is not set", file=sys.stderr)
        sys.exit(1)

    out = sys.stdout
    try:
        working_directory = os.getcwd()

        # Everything the model is told about up front has to be ready before the first request,
        # including the language server's configuration.
        language_server = LanguageServer.connect_if_available()
        skills = Skills.discover(working_directory)

        system_parts = []
        if not skills.is_empty():
            system_parts.append(skills.catalog())
        if language_server is not None:
            system_parts.append(LSP_GUIDANCE)
        system_prompt = "\n\n".join(system_parts) if system_parts else None

        tools = Tools(working_directory, language_server)
        agent = Agent(ChatClient(base_url, api_key), tools, skills, system_prompt)
        out.write(answer(agent, skills, prompt))
        out.flush()
    except Exception as e:
        out.flush()
        print("Error: " + error_message(e), file=sys.stderr)
        sys.exit(1)


def answer(agent: Agent, skills: Skills, prompt: str) -> str:
    """
    A prompt starting with /name invokes skills directly. Their instructions
    replace the prompt, one user message per skill. A forked skill runs in a
    subagent, and its answer is the answer.
    """
    expansion = skills.expand(strip(prompt))
    if not expansion.skills:
        messages = agent.new_conversation()
        Agent.add_user_message(messages, prompt)
        return agent.run(messages)
    first = expansion.skills[0]
    if first.forked:
        return agent.run_subagent(first, expansion.arguments, 1)
    messages = agent.new_conversation()
    for skill in expansion.skills:
        Agent.add_user_message(messages, skill.instructions(expansion.arguments))
    return agent.run(messages)


if __name__ == "__main__":
    # The answer goes out as UTF-8, exactly as written, whatever the platform's defaults are.
    sys.stdout.reconfigure(encoding="utf-8", errors="replace", newline="\n")
    sys.stderr.reconfigure(encoding="utf-8", errors="replace")
    main()
