# Claude Code in C#

My take on the [CodeCrafters "Build your own Claude Code"](https://app.codecrafters.io/courses/claude-code/overview)
challenge. It's a coding agent: it sends a prompt to an LLM through an
OpenAI-compatible API, runs the tools the model asks for, and loops until the
model has an answer. It covers the base course and both extensions, Skills and
the Language Server Protocol.

It's a port of my Java solution, with the same behavior, prompts and tool
definitions. It needs no NuGet packages: HTTP is `HttpClient` and JSON is
`System.Text.Json`.

## Running it

You'll need .NET 10 and an [OpenRouter](https://openrouter.ai) API key.

```sh
export OPENROUTER_API_KEY=sk-or-...
./your_program.sh -p "Read README.md and summarize it"
./your_program.sh -p "/deploy staging eu-west"     # run a skill directly
```

`OPENROUTER_BASE_URL` points it at another compatible endpoint. The model is
`anthropic/claude-haiku-4.5`.

## Tools

| Tool | What it does |
| --- | --- |
| `Read` | Returns a file's contents exactly |
| `Write` | Creates or overwrites a file, creating its folders, then tells the language server about the change |
| `Bash` | Runs a command with `bash -c` in the working directory, and returns stdout and stderr together, plus the exit code if it failed. Gives up after 120 seconds |
| `Skill` | Loads a skill's instructions, or runs a forked skill in a subagent. Offered only when the project has skills |
| `LSP` | `goToDefinition` and `findReferences` through the course's language server. Offered only when `CODECRAFTERS_LSP_URL` is set |

A tool that fails reports the error back to the model as its result, so the
model can try something else instead of the run crashing.

## How it fits together

| File | What it does |
| --- | --- |
| `Program` | Sets up the skills, the language server and the system prompt, then runs the prompt |
| `Agent` | The agent loop, the `Skill` tool and subagents (see below) |
| `ChatClient` | One chat-completions request. It retries rate limits and server errors |
| `Tools` | Tool specifications, plus `Read`, `Write`, `Bash` and the routing for `LSP` |
| `Skills`, `Frontmatter` | Finding, advertising and expanding skills (see below) |
| `LanguageServer` | Document tracking and navigation requests (see below) |
| `LSPClient` | The course-supplied HTTP transport, unchanged |

**`Agent`:** after each model reply, every tool call is run and its result added
to the conversation. This repeats until the model answers without asking for a
tool. A subagent is the same loop over a new conversation.

**Skills:** skills live in `.claude/skills/<name>/SKILL.md`. Only their names
and descriptions go into the system prompt; a skill's body is loaded when the
skill is used.
- **Slash commands:** a prompt like `/apple /grape 4127` expands every leading
  skill name. The first word that isn't a skill name, and everything after it,
  becomes the arguments for all of them.
- **Placeholders:** `$ARGUMENTS`, `$ARGUMENTS[n]` and `$n` are filled in with the
  arguments.
- **Locations:** each loaded body starts with the skill's folder, so paths like
  `scripts/checksum.sh` in the body can be resolved.
- **Model-invoked skills:** the model can load a skill itself with the `Skill`
  tool.
- **Forked skills:** a skill with `context: fork` runs in a subagent that sees
  only the skill's instructions. Only its answer comes back.
- **Hidden skills:** `disable-model-invocation: true` leaves a skill out of the
  catalog. It can still be run as a slash command.

**`Frontmatter`:** parses the YAML header in front of each skill. It handles
plain, quoted, wrapped, `|` and `>` values. Its text helpers follow Java's
whitespace rules, so skills parse exactly as they did in the Java version.

**`LanguageServer`:** before the first model request, it reads the server's
`extensionToLanguage` mapping. A file is sent with `didOpen` before its first
lookup.
- **Positions:** the tool counts lines and characters from 1; the protocol
  counts from 0, so they are converted.
- **Results:** server results are passed through untouched.
- **After a `Write`:** an open file gets `didChange` with its next version
  number, and a file the server doesn't have open yet gets `didOpen` with the
  new contents. Each file has its own version count, so later lookups see the
  edited code.

**`Bash` and stderr:** .NET can't give a child one pipe for both stdout and
stderr, so the tool starts `bash -c 'exec </dev/null 2>&1; exec bash -c "$1"'`.
The first bash points both streams at the pipe and then replaces itself with
`bash -c <command>`, so the command runs exactly as `bash -c` would run it.

## Limits

- **No streaming:** the answer is printed once the model is done.
- **No permission prompts:** every tool call runs without asking.
- **Project skills only:** only `.claude/skills` in the working directory is
  read, not `~/.claude/skills`.
- **Partial skill fields:** `allowed-tools`, `agent` and named arguments are
  ignored.
