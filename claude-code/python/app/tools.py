"""The file and shell tools: their specifications for the model, and what they do when called."""

import json
import os
import subprocess
import threading

BASH_TIMEOUT_SECONDS = 120
MAX_OUTPUT = 100_000


class Tools:
    def __init__(self, working_directory: str, language_server=None):
        self.working_directory = working_directory
        self.language_server = language_server  # None when there's no server to keep in sync

    def add_specifications(self, tools: list) -> None:
        read = function(tools, "Read", "Read and return the contents of a file")
        string_property(read, "file_path", "Absolute path, or a path relative to the agent's current working directory.")
        required(read, "file_path")

        write = function(tools, "Write", "Write content to a file")
        string_property(write, "file_path", "Absolute path, or a path relative to the agent's current working directory.")
        string_property(write, "content", "The content to write to the file")
        required(write, "file_path", "content")

        bash = function(tools, "Bash", "Execute a shell command")
        string_property(bash, "command", "The command to execute")
        required(bash, "command")

        if self.language_server is not None:
            lsp = function(tools, "LSP", "Returns raw language-server results with file URIs and zero-based UTF-16 ranges.")
            properties = lsp["properties"]
            properties["operation"] = {"type": "string", "enum": ["goToDefinition", "findReferences"]}
            string_property(lsp, "filePath", "Absolute path, or a path relative to the agent's current working directory.")
            properties["line"] = {"type": "integer", "minimum": 1, "description": "1-based line number of the symbol."}
            properties["character"] = {
                "type": "integer",
                "minimum": 1,
                "description": "1-based character offset in UTF-16 code units (same as character count for ASCII).",
            }
            required(lsp, "operation", "filePath", "line", "character")

    def run(self, name: str, arguments) -> str | None:
        """Runs one of this class's tools, or returns None if the name isn't one of them."""
        match name.lower():
            case "read":
                return self._read(self._path(arguments, "file_path"))
            case "write":
                return self._write(self._path(arguments, "file_path"), text(arguments, "content"))
            case "bash":
                return self._bash(text(arguments, "command"))
            case "lsp":
                if self.language_server is None:
                    return "Error: no language server is configured"
                return self.language_server.navigate(
                    text(arguments, "operation"),
                    self._path(arguments, "filePath"),
                    as_int(field(arguments, "line"), 0),
                    as_int(field(arguments, "character"), 0),
                )
            case _:
                return None

    def _read(self, file: str) -> str:
        """The contents exactly as they are, so the model can quote them."""
        try:
            with open(file, encoding="utf-8", newline="") as f:
                return f.read()
        except FileNotFoundError:
            return "Error: file not found: " + file

    def _write(self, file: str, content: str) -> str:
        parent = os.path.dirname(file)
        if parent:
            os.makedirs(parent, exist_ok=True)
        data = content.encode("utf-8")
        with open(file, "wb") as f:
            f.write(data)
        # The file is saved first, so the server is told about what's really on disk.
        if self.language_server is not None:
            self.language_server.file_written(file, content)
        return "Wrote " + str(len(data)) + " bytes to " + file

    def _bash(self, command: str) -> str:
        """Runs the command with bash in the working directory. stdout and stderr come back together."""
        process = subprocess.Popen(
            ["bash", "-c", command],
            cwd=self.working_directory,
            stdin=subprocess.DEVNULL,  # commands can't wait on our stdin
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
        )
        # Read on another thread, so a chatty command can't fill the pipe and stall.
        output = []

        def read_all():
            try:
                output.append(process.stdout.read().decode("utf-8", errors="replace"))
            except (OSError, ValueError):
                pass  # the process went away; whatever was read so far is kept

        reader = threading.Thread(target=read_all, daemon=True)
        reader.start()
        try:
            process.wait(timeout=BASH_TIMEOUT_SECONDS)
        except subprocess.TimeoutExpired:
            process.kill()
            reader.join(1)
            return _truncate("".join(output)) + "\nError: command timed out after " + str(BASH_TIMEOUT_SECONDS) + " seconds"
        reader.join()
        process.stdout.close()
        result = _truncate("".join(output))
        exit_code = process.returncode
        if exit_code < 0:
            exit_code = 128 - exit_code  # killed by a signal, reported the way a shell does
        if exit_code == 0:
            return result
        return result + ("" if not result or result.endswith("\n") else "\n") + "Exit code: " + str(exit_code)

    def _path(self, arguments, name: str) -> str:
        return os.path.normpath(os.path.join(self.working_directory, text(arguments, name)))


def _truncate(output: str) -> str:
    if len(output) <= MAX_OUTPUT:
        return output
    return output[:MAX_OUTPUT] + "\n... (output truncated, " + str(len(output) - MAX_OUTPUT) + " more characters)"


def function(tools: list, name: str, description: str) -> dict:
    """Adds {"type": "function", "function": {...}} and returns its empty "parameters" schema to fill in."""
    parameters = {"type": "object", "properties": {}}
    tools.append({"type": "function", "function": {"name": name, "description": description, "parameters": parameters}})
    return parameters


def string_property(parameters: dict, name: str, description: str) -> None:
    parameters["properties"][name] = {"type": "string", "description": description}


def required(parameters: dict, *names: str) -> None:
    parameters["required"] = list(names)


# JSON values are read the way the Java version's Jackson reads them.
_MISSING = object()


def field(node, name: str):
    """node.path(name): the value, or _MISSING when node isn't an object or has no such field."""
    if isinstance(node, dict) and name in node:
        return node[name]
    return _MISSING


def to_json(value) -> str:
    """Compact JSON, as JsonNode.toString() writes it."""
    return json.dumps(value, ensure_ascii=False, separators=(",", ":"))


def as_text(value, default: str | None = None) -> str:
    """JsonNode.asText() / asText(default): text for scalars, "" for objects and arrays."""
    if value is _MISSING:
        return "" if default is None else default
    if value is None:
        return "null" if default is None else default
    if isinstance(value, str):
        return value
    if isinstance(value, bool):
        return "true" if value else "false"
    if isinstance(value, (int, float)):
        return to_json(value)
    return ""


def as_int(value, default: int) -> int:
    """JsonNode.asInt(default)."""
    if isinstance(value, bool):
        return 1 if value else 0
    if isinstance(value, int):
        return value
    if isinstance(value, float):
        return int(value)
    if isinstance(value, str):
        try:
            return int(value.strip())
        except ValueError:
            return default
    return default


def text(arguments, name: str) -> str:
    """A required argument as text. Anything that isn't a string is passed on as its JSON."""
    value = field(arguments, name)
    if value is _MISSING or value is None:
        raise ValueError("missing required argument: " + name)
    return value if isinstance(value, str) else to_json(value)
