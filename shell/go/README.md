# A POSIX-ish shell in Go

A Go port of my [CodeCrafters "Build your own Shell"](https://app.codecrafters.io/courses/shell/overview)
solution, covering the base stages and every extension.

It has builtins (`cd`, `complete`, `declare`, `echo`, `exit`, `history`, `jobs`, `pwd`,
`type`), quoting, `>`/`>>`/`2>` redirection, pipelines, background jobs, history with
arrow keys and `HISTFILE`, TAB completion (including `complete -C` scripts) and `$VAR`
expansion.

## Running it

You need Go 1.27. It targets Linux.

```sh
./your_program.sh
```

Run `codecrafters submit` to have CodeCrafters test it.

## Where things are

| File | What it does |
| --- | --- |
| `app/main.go` | The main loop, and the state builtins can change |
| `app/parser.go` | Quotes, escapes, expansion and operators |
| `app/runner.go` | Starts programs and builtins, connects the pipes, waits |
| `app/builtins.go` | The builtins and the PATH lookup |
| `app/jobs.go` | Background job bookkeeping |
| `app/history.go` | Command history in memory and on disk |
| `app/editor.go` | Line editing: keys, arrows, TAB |
| `app/completer.go` | Decides what TAB should do |
| `app/term_linux.go` | Raw mode through termios (a no-op twin covers other systems) |
| `app/exec_*.go` | What counts as executable, per platform |

No `&&`, `;`, `<`, `2>&1`, globbing or `$?`. Once a pipeline's last command exits, the rest
get 200ms and are then stopped, so `tail -f file | head -n 5` doesn't hang.
