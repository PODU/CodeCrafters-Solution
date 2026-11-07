"""
Skills: folders under .claude/skills/, each holding a SKILL.md with YAML
frontmatter (name, description, ...) and a body of instructions.
https://agentskills.io/specification
"""

import os
import re
from dataclasses import dataclass

from app.frontmatter import Frontmatter, is_blank, strip

# Java's \s and \d are ASCII-only; Python's are Unicode-aware unless told otherwise.
_TOKEN = re.compile(r"[^ \t\n\x0b\f\r]+")
_WHITESPACE_RUN = re.compile(r"[ \t\n\x0b\f\r]+")
_PLACEHOLDER = re.compile(r"\$ARGUMENTS\[([0-9]+)]|\$ARGUMENTS|\$([0-9]+)")


@dataclass(frozen=True)
class Skill:
    """
    One skill. folder is how the skill's files are named in messages: relative
    to the working directory when possible, like ".claude/skills/apple".
    """

    name: str
    description: str
    body: str
    folder: str
    forked: bool
    model_invocable: bool

    def instructions(self, arguments: str) -> str:
        """The body as the model gets it: the skill's location first, so relative paths in it make sense."""
        return (
            "Skill: " + self.name + " (located at " + self.folder + ")\n"
            + "Paths in the instructions below are relative to that folder.\n\n"
            + substitute(self.body, arguments)
        )


@dataclass(frozen=True)
class Expansion:
    """The result of expanding the slash commands at the start of a prompt."""

    skills: list[Skill]
    arguments: str


class Skills:
    def __init__(self):
        self._by_name: dict[str, Skill] = {}

    @staticmethod
    def discover(working_directory: str) -> "Skills":
        """Finds the skills under <working_directory>/.claude/skills, sorted by folder name."""
        skills = Skills()
        root = os.path.join(working_directory, ".claude", "skills")
        if not os.path.isdir(root):
            return skills
        folders = sorted(
            os.path.join(root, entry)
            for entry in os.listdir(root)
            if os.path.isfile(os.path.join(root, entry, "SKILL.md"))
        )
        for folder in folders:
            with open(os.path.join(folder, "SKILL.md"), encoding="utf-8", newline="") as f:
                text = f.read()
            parsed = Frontmatter.parse(text)
            # The standard says name must match the folder. If they disagree, the folder wins,
            # since that's what a /command refers to.
            name = os.path.basename(folder)
            description = parsed.fields.get("description", "")
            forked = (parsed.fields.get("context") or "").lower() == "fork"
            model_invocable = (parsed.fields.get("disable-model-invocation") or "").lower() != "true"
            if _starts_with(folder, working_directory):
                location = os.path.relpath(folder, working_directory).replace("\\", "/")
            else:
                location = folder
            skills._by_name[name] = Skill(name, description, parsed.body, location, forked, model_invocable)
        return skills

    def is_empty(self) -> bool:
        return not self._by_name

    def find(self, name: str) -> Skill | None:
        return self._by_name.get(name)

    def catalog(self) -> str:
        """The catalog for the system prompt: names and descriptions only, never the bodies."""
        text = "You have access to the following skills:\n\n"
        for skill in self._by_name.values():
            if skill.model_invocable:
                text += "- " + skill.name + ": " + skill.description + "\n"
        text += "\nIf a skill matches the user's request, call the Skill tool with its name\n"
        text += "and follow the instructions it returns."
        return text

    def expand(self, prompt: str) -> Expansion:
        """
        Expands "/apple /grape 4127". Every leading token naming a skill is expanded.
        The first token that doesn't, and everything after it, is the argument text
        for all of them. A forked skill runs on its own, so it only expands as the
        first and only skill.
        """
        expanded: list[Skill] = []
        arguments_start = len(prompt)
        for token in _TOKEN.finditer(prompt):
            word = token.group()
            skill = self._by_name.get(word[1:]) if word.startswith("/") else None
            stacks_with_previous = not expanded or (
                skill is not None and not skill.forked and not expanded[0].forked
            )
            if skill is None or not stacks_with_previous:
                arguments_start = token.start()
                break
            expanded.append(skill)
        return Expansion(expanded, prompt if not expanded else strip(prompt[arguments_start:]))


def substitute(body: str, arguments: str) -> str:
    """
    Fills in $ARGUMENTS (the whole argument text), and $ARGUMENTS[n] or $n (one
    whitespace-separated argument, counting from 0). Missing ones become "".
    A body without placeholders still sees its arguments, appended at the end,
    as Claude Code does.
    """
    words = [] if is_blank(arguments) else _WHITESPACE_RUN.split(strip(arguments))
    if not _PLACEHOLDER.search(body):
        return body if is_blank(arguments) else body + "\n\nARGUMENTS: " + arguments

    def fill(placeholder: re.Match) -> str:
        index = placeholder.group(1) if placeholder.group(1) is not None else placeholder.group(2)
        if index is None:
            return arguments
        n = int(index)
        return words[n] if n < len(words) else ""

    return _PLACEHOLDER.sub(fill, body)


def _starts_with(path: str, prefix: str) -> bool:
    """Path.startsWith: whole path components, not characters."""
    path_parts = os.path.normpath(path).split(os.sep)
    prefix_parts = os.path.normpath(prefix).split(os.sep)
    return path_parts[: len(prefix_parts)] == prefix_parts
