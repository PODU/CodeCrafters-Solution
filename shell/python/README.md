# A POSIX-ish shell in Python

A Python port of my [CodeCrafters "Build your own Shell"](https://app.codecrafters.io/courses/shell/overview)
solution, covering the base stages and every extension.

It has builtins (`cd`, `complete`, `declare`, `echo`, `exit`, `history`, `jobs`, `pwd`,
`type`), quoting, `>`/`>>`/`2>` redirection, pipelines, background jobs, history with
arrow keys and `HISTFILE`, TAB completion (including `complete -C` scripts) and `$VAR`
expansion.

## Running it

You need Python 3.14 and [uv](https://docs.astral.sh/uv/). It targets Linux.

```sh
./your_program.sh
```

Run `codecrafters submit` to have CodeCrafters test it.

## Where things are

| File | What it does |
| --- | --- |
| `app/main.py` | The main loop, and the state builtins can change |
| `app/parser.py` | Quotes, escapes, expansion and operators |
| `app/runner.py` | Starts programs and builtins, connects the pipes, waits |
| `app/builtins.py` | The builtins and the PATH lookup |
| `app/jobs.py` | Background job bookkeeping |
| `app/history.py` | Command history in memory and on disk |
| `app/editor.py` | Raw-mode line editing: keys, arrows, TAB |
| `app/completer.py` | Decides what TAB should do |

No `&&`, `;`, `<`, `2>&1`, globbing or `$?`. Once a pipeline's last command exits, the rest
get 200ms and are then stopped, so `tail -f file | head -n 5` doesn't hang.
