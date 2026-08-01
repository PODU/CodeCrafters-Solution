# A POSIX-ish shell in Dart

A Dart port of my [CodeCrafters "Build your own Shell"](https://app.codecrafters.io/courses/shell/overview)
solution, covering the base stages and every extension.

It has builtins (`cd`, `complete`, `declare`, `echo`, `exit`, `history`, `jobs`, `pwd`,
`type`), quoting, `>`/`>>`/`2>` redirection, pipelines, background jobs, history with
arrow keys and `HISTFILE`, TAB completion (including `complete -C` scripts) and `$VAR`
expansion.

## Running it

You need Dart 3.11. It targets Linux.

```sh
./your_program.sh
```

Run `codecrafters submit` to have CodeCrafters test it.

## Where things are

| File | What it does |
| --- | --- |
| `bin/main.dart` | Entry point |
| `lib/shell.dart` | The main loop, builtins, history and jobs |
| `lib/parser.dart` | Quotes, escapes, expansion and operators |
| `lib/runner.dart` | Starts programs and passes data between them |
| `lib/editor.dart` | Line editing, completion, and raw mode through `stty` |
| `lib/output.dart` | Synchronous output |

Output is written synchronously, since the line editor blocks the event loop while it waits
for keys. A lone program with nothing to redirect shares the terminal. Anything else is
piped through the shell, and the first command of a pipeline gets an empty stdin.

No `&&`, `;`, `<`, `2>&1`, globbing or `$?`. Once a pipeline's last command exits, the rest
get 200ms and are then stopped, so `tail -f file | head -n 5` doesn't hang.
