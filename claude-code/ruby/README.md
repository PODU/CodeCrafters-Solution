# Claude Code in Ruby

This is a Ruby port of my solution to the CodeCrafters
["Build your own Claude Code"](https://app.codecrafters.io/courses/claude-code/overview) challenge. It's a coding agent: it
sends a prompt to an LLM through an OpenAI-compatible API, runs the tools the model asks for, and loops until the model has an
answer. Its behavior, wire format and tool output match the Java reference version.

It's built with only the Ruby standard library (net/http, json, open3).

## Running it

You'll need Ruby and Bundler and an [OpenRouter](https://openrouter.ai) API key.

```sh
export OPENROUTER_API_KEY=sk-or-...
./your_program.sh -p "Read README.md and summarize it"
./your_program.sh -p "/deploy staging eu-west"     # run a skill directly
```

`OPENROUTER_BASE_URL` points it at another compatible endpoint. The model is `anthropic/claude-haiku-4.5`.

## Tools

| Tool | What it does |
| --- | --- |
| `Read` | Returns a file's contents exactly |
| `Write` | Creates or overwrites a file (making its folders), then tells the language server about the change |
| `Bash` | Runs `bash -c <command>` in the working directory. stdout and stderr come back together, plus `Exit code: N` on failure. Gives up after 120 seconds and truncates output over 100,000 characters |
| `Skill` | Loads a skill's instructions, or runs a `context: fork` skill in a subagent. Offered only when `.claude/skills` has skills |
| `LSP` | `goToDefinition` and `findReferences` through the course's language server, with results passed through raw. Offered only when `CODECRAFTERS_LSP_URL` is set |

A tool that fails sends `Error: ...` back to the model as its result, so the run doesn't crash.

## Wire format

The port sends `POST $OPENROUTER_BASE_URL/chat/completions` (default `https://openrouter.ai/api/v1`) with
`Authorization: Bearer $OPENROUTER_API_KEY` and `{"model": "anthropic/claude-haiku-4.5", "messages": [...], "tools": [...]}`.
It retries rate limits (429) and server errors (5xx) up to 3 times. The final answer goes to stdout with no trailing
newline. `[tool] <name> <arguments>` logs go to stderr.

## Layout

| File | What it does |
| --- | --- |
| `app/main.rb` | Arguments, environment, system prompt, slash-command expansion |
| `app/agent.rb` | The agent loop, the Skill tool and subagents |
| `app/chat_client.rb` | One chat-completions request, with retries |
| `app/tools.rb` | Tool specifications, and Read, Write and Bash |
| `app/language_server.rb` | Document tracking and navigation requests |
| `app/skills.rb` | Discovery, catalog, `/name` expansion and placeholders |
| `app/frontmatter.rb` | The small YAML reader for SKILL.md |
| `app/lsp_client.rb` | LSP transport client, written to match the course-supplied ones |

## Stages covered

- **Base:** communicate with the LLM, advertise and execute Read, the agent loop, Write, Bash.
- **Skills:** advertising, `/name` invocation, arguments (`$ARGUMENTS`, `$ARGUMENTS[n]`, `$n`), stacking, bundled scripts,
  the model-invoked `Skill` tool, and forked subagents (plus `disable-model-invocation`).
- **LSP:** the LSP tool, goToDefinition, findReferences, and keeping documents in sync after Write
  (`didOpen`/`didChange` with rising versions).
- **Not covered:** LSP stage 5 (diagnostics). The Java reference doesn't cover it either.

## Status

**Tested** in Docker (Ruby 3.4) against the local mock API: 28/28 cases pass, and `bundle exec` starts it with the shipped Gemfile. This course has no official Ruby starter, so the layout (`buildpack: ruby-3.4`, `bundle exec ruby app/main.rb`) follows other CodeCrafters Ruby starters.
