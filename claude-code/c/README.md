# Claude Code in C

My take on the [CodeCrafters "Build your own Claude Code"](https://app.codecrafters.io/courses/claude-code/overview)
challenge. It's a coding agent: it sends a prompt to an LLM through an
OpenAI-compatible API, runs the tools the model asks for, and loops until the
model has an answer. It covers the base course and both extensions, Skills and
the Language Server Protocol.

## Running it

You'll need a C23 compiler, CMake, [vcpkg](https://vcpkg.io) (for libcurl and
cJSON), Linux, and an
[OpenRouter](https://openrouter.ai) API key.

```sh
export VCPKG_ROOT=/path/to/vcpkg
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
| `main.c` | Sets up the skills, the language server and the system prompt, then runs the prompt |
| `agent.c` | The agent loop, the `Skill` tool and subagents (see below) |
| `chat_client.c` | One chat-completions request, sent with libcurl. It retries rate limits and server errors |
| `tools.c` | Tool specifications, plus `Read`, `Write`, `Bash` and the routing for `LSP` |
| `skills.c`, `frontmatter.c` | Finding, advertising and expanding skills (see below) |
| `language_server.c` | Document tracking and navigation requests (see below) |
| `lsp_client.h` | The course-supplied HTTP transport, unchanged |
| `util.c` | Allocation, a string buffer, Java-compatible whitespace and UTF-8 handling, file reading and JSON helpers |

Errors work the same way throughout: a function that can fail returns `NULL`
(or `-1`) and hands back a message through a `char **error` argument.

**`agent.c`:** after each model reply, every tool call is run and its result
added to the conversation. This repeats until the model answers without asking
for a tool. A subagent is the same loop over a new conversation.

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

**`frontmatter.c`:** parses the YAML header in front of each skill. It handles
plain, quoted, wrapped, `|` and `>` values.

**`language_server.c`:** before the first model request, it reads the server's
`extensionToLanguage` mapping. A file is sent with `didOpen` before its first
lookup.
- **Positions:** the tool counts lines and characters from 1; the protocol
  counts from 0, so they are converted.
- **Results:** server results are passed through untouched.
- **After a `Write`:** an open file gets `didChange` with its next version
  number, and a file the server doesn't have open yet gets `didOpen` with the
  new contents. Each file has its own version count, so later lookups see the
  edited code.

## Limits

- **No streaming:** the answer is printed once the model is done.
- **No permission prompts:** every tool call runs without asking.
- **Project skills only:** only `.claude/skills` in the working directory is
  read, not `~/.claude/skills`.
- **Partial skill fields:** `allowed-tools`, `agent` and named arguments are
  ignored.
- **Linux only:** `Bash` uses `fork`, `pipe2` and `poll`, so it builds on Linux
  (where CodeCrafters runs it), not on macOS or natively on Windows.
- **C strings:** text is handled as NUL-terminated UTF-8, so a `\0` inside file
  contents, tool arguments or a frontmatter value ends the text there.
