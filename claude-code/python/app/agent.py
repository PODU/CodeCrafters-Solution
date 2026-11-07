"""
The agent loop: send the conversation to the model, run whatever tools it
asks for, send back their results, and repeat until it answers in plain text.
"""

import json
import sys

from app.chat_client import ChatClient
from app.frontmatter import is_blank
from app.skills import Skill, Skills
from app.tools import Tools, as_text, field, function, required, string_property, text

# A safety net against a model that never stops calling tools. Real tasks need far fewer.
MAX_TURNS = 200
# Forked skills can call skills too. This stops a skill that keeps forking itself.
MAX_SUBAGENT_DEPTH = 3


class Agent:
    def __init__(self, chat: ChatClient, tools: Tools, skills: Skills, system_prompt: str | None):
        self.chat = chat
        self.tools = tools
        self.skills = skills
        self.system_prompt = system_prompt  # None when there's nothing to say beyond the tools
        self.tool_specifications: list = []
        tools.add_specifications(self.tool_specifications)
        if not skills.is_empty():
            skill = function(self.tool_specifications, "Skill", "Load a skill's instructions into the conversation")
            string_property(skill, "name", "The name of the skill to use")
            string_property(skill, "args", "Optional arguments for the skill")
            required(skill, "name")

    def new_conversation(self) -> list:
        messages = []
        if self.system_prompt is not None:
            messages.append({"role": "system", "content": self.system_prompt})
        return messages

    @staticmethod
    def add_user_message(messages: list, content: str) -> None:
        messages.append({"role": "user", "content": content})

    def run(self, messages: list, depth: int = 0) -> str:
        """Runs the loop over a conversation and returns the model's final answer."""
        for _ in range(MAX_TURNS):
            reply = self.chat.complete(messages, self.tool_specifications)
            tool_calls = reply.get("tool_calls")

            # Keep the assistant's turn exactly as needed for the next request: its
            # text, and its tool calls, which the tool results below refer back to.
            assistant = {"role": "assistant", "content": reply.get("content")}
            messages.append(assistant)
            if not isinstance(tool_calls, list) or not tool_calls:
                return _text_of(reply.get("content"))
            assistant["tool_calls"] = tool_calls

            for call in tool_calls:
                fn = field(call, "function")
                name = as_text(field(fn, "name"))
                print("[tool] " + name + " " + as_text(field(fn, "arguments")), file=sys.stderr, flush=True)
                result = self._execute(name, as_text(field(fn, "arguments"), ""), depth)
                messages.append({"role": "tool", "tool_call_id": as_text(field(call, "id")), "content": result})
        raise OSError("the model was still calling tools after " + str(MAX_TURNS) + " turns")

    def _execute(self, name: str, raw_arguments: str, depth: int) -> str:
        """
        Runs one tool call. Failures go back to the model as the tool's result,
        so it can see what went wrong and try something else.
        """
        try:
            arguments = {} if is_blank(raw_arguments) else json.loads(raw_arguments)
            if name.lower() == "skill":
                return self._invoke_skill(text(arguments, "name"), as_text(field(arguments, "args"), ""), depth)
            result = self.tools.run(name, arguments)
            return result if result is not None else "Error: unknown tool " + name
        except Exception as e:
            return "Error: " + error_message(e)

    def _invoke_skill(self, requested: str, arguments: str, depth: int) -> str:
        """
        The Skill tool. An ordinary skill's instructions come back as the result, and
        the model follows them. A forked skill runs in a subagent instead: a fresh
        conversation that starts from the skill's instructions alone. Only its answer
        comes back.
        """
        skill = self.skills.find(requested[1:] if requested.startswith("/") else requested)
        if skill is None or not skill.model_invocable:
            return "Error: no skill named " + requested
        if not skill.forked:
            return skill.instructions(arguments)
        if depth >= MAX_SUBAGENT_DEPTH:
            return "Error: skills are nested too deeply to fork another subagent"
        return (
            "Skill " + skill.name + " ran in a separate context and returned: "
            + self.run_subagent(skill, arguments, depth + 1)
        )

    def run_subagent(self, skill: Skill, arguments: str, depth: int) -> str:
        """A second run of the loop with a conversation of its own. It never sees the conversation that started it."""
        messages = self.new_conversation()
        Agent.add_user_message(messages, skill.instructions(arguments))
        return self.run(messages, depth)


def _text_of(content) -> str:
    """Message content is usually a string, but may be a list of parts."""
    if content is None:
        return ""
    if isinstance(content, list):
        return "".join(as_text(field(part, "text"), "") for part in content)
    return as_text(content)


def error_message(e: BaseException) -> str:
    # Fall back to the type name for exceptions with no message.
    return str(e) or type(e).__name__
