# A POSIX-ish shell in C

A C port of my [CodeCrafters "Build your own Shell"](https://app.codecrafters.io/courses/shell/overview)
solution, covering the base stages and every extension.

It has builtins (`cd`, `complete`, `declare`, `echo`, `exit`, `history`, `jobs`, `pwd`,
`type`), quoting, `>`/`>>`/`2>` redirection, pipelines, background jobs, history with
arrow keys and `HISTFILE`, TAB completion (including `complete -C` scripts) and `$VAR`
expansion.

## Running it

You need a C23 compiler and CMake. It targets Linux.

```sh
./your_program.sh
```

Run `codecrafters submit` to have CodeCrafters test it.

## Where things are

| File | What it does |
| --- | --- |
| `src/main.c` | The main loop, variables and path resolution |
| `src/parser.c` | Quotes, escapes, expansion and operators |
| `src/runner.c` | fork/exec, pipes, redirections, waiting, job table |
| `src/builtins.c` | The builtins, PATH lookup and history |
| `src/editor.c` | Raw-mode (termios) line editing |
| `src/completer.c` | Decides what TAB should do |
| `src/util.c` | Strings, vectors and small helpers |
| `src/shell.h` | Shared types |

Builtins inside a pipeline run in a forked child, so `ls | type exit` gives `ls` SIGPIPE the
natural way.

No `&&`, `;`, `<`, `2>&1`, globbing or `$?`. Once a pipeline's last command exits, the rest
get 200ms and are then stopped, so `tail -f file | head -n 5` doesn't hang.
