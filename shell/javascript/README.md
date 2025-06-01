# A POSIX-ish shell in JavaScript

A JavaScript port of my [CodeCrafters "Build your own Shell"](https://app.codecrafters.io/courses/shell/overview)
solution, covering the base stages and every extension.

It has builtins (`cd`, `complete`, `declare`, `echo`, `exit`, `history`, `jobs`, `pwd`,
`type`), quoting, `>`/`>>`/`2>` redirection, pipelines, background jobs, history with
arrow keys and `HISTFILE`, TAB completion (including `complete -C` scripts) and `$VAR`
expansion.

## Running it

You need Node.js. It targets Linux.

```sh
./your_program.sh
```

Run `codecrafters submit` to have CodeCrafters test it.

## Where things are

| File | What it does |
| --- | --- |
| `app/main.js` | Entry point |
| `app/shell.js` | The main loop, and the state builtins can change |
| `app/parser.js` | Quotes, escapes, expansion and operators |
| `app/runner.js` | Starts programs and builtins, connects the pipes, waits; job table |
| `app/builtins.js` | The builtins and the PATH lookup |
| `app/history.js` | Command history in memory and on disk |
| `app/output.js` | Where builtin output goes |
| `app/editor.js` | Line editing: keys, arrows, TAB |
| `app/completer.js` | Decides what TAB should do |

The shell never blocks the event loop: keys come from an awaited byte queue, so background
jobs are noticed when they exit.

No `&&`, `;`, `<`, `2>&1`, globbing or `$?`. Once a pipeline's last command exits, the rest
get 200ms and are then stopped, so `tail -f file | head -n 5` doesn't hang.
