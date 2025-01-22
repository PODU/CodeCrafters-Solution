# A POSIX-ish shell in Elixir

A Elixir port of my [CodeCrafters "Build your own Shell"](https://app.codecrafters.io/courses/shell/overview)
solution, covering the base stages and every extension.

It has builtins (`cd`, `complete`, `declare`, `echo`, `exit`, `history`, `jobs`, `pwd`,
`type`), quoting, `>`/`>>`/`2>` redirection, pipelines, background jobs, history with
arrow keys and `HISTFILE`, TAB completion (including `complete -C` scripts) and `$VAR`
expansion.

## Running it

You need Elixir 1.19. It targets Linux.

```sh
./your_program.sh
```

Run `codecrafters submit` to have CodeCrafters test it.

## Where things are

| File | What it does |
| --- | --- |
| `lib/main.ex` | The escript's entry point |
| `lib/shell.ex` | The main loop, and the state builtins can change |
| `lib/shell/parser.ex` | Quotes, escapes, expansion and operators |
| `lib/shell/runner.ex` | Starts programs and wires them up |
| `lib/shell/builtins.ex` | The builtins and the PATH lookup |
| `lib/shell/jobs.ex` | Background job bookkeeping |
| `lib/shell/history.ex` | History files |
| `lib/shell/editor.ex` | Line editing, and raw mode through `stty` |
| `lib/shell/completer.ex` | Decides what TAB should do |

Erlang ports can't close a child's stdin while still reading its output, so each program runs
under `sh -c 'exec ...'` with its arguments quoted, and named pipes connect pipeline stages.
Ctrl-C while a program runs is left to the BEAM's defaults.

No `&&`, `;`, `<`, `2>&1`, globbing or `$?`. Once a pipeline's last command exits, the rest
get 200ms and are then stopped, so `tail -f file | head -n 5` doesn't hang.
