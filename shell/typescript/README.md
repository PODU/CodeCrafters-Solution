# A POSIX-ish shell in TypeScript

A TypeScript port of my [CodeCrafters "Build your own Shell"](https://app.codecrafters.io/courses/shell/overview)
solution, covering the base stages and every extension.

It has builtins (`cd`, `complete`, `declare`, `echo`, `exit`, `history`, `jobs`, `pwd`,
`type`), quoting, `>`/`>>`/`2>` redirection, pipelines, background jobs, history with
arrow keys and `HISTFILE`, TAB completion (including `complete -C` scripts) and `$VAR`
expansion.

## Running it

You need Bun. It targets Linux.

```sh
./your_program.sh
```

Run `codecrafters submit` to have CodeCrafters test it.

## Where things are

| File | What it does |
| --- | --- |
| `app/main.ts` | Entry point |
| `app/shell.ts` | The main loop, and the state builtins can change |
| `app/parser.ts` | Quotes, escapes, expansion and operators |
| `app/runner.ts` | Starts programs and builtins, connects the pipes, waits; job table |
| `app/builtins.ts` | The builtins and the PATH lookup |
| `app/history.ts` | Command history in memory and on disk |
| `app/output.ts` | Where builtin output goes |
| `app/editor.ts` | Line editing: keys, arrows, TAB |
| `app/completer.ts` | Decides what TAB should do |

It only uses erasable TypeScript, so it also runs on Node 22+ as `node app/main.ts`.

No `&&`, `;`, `<`, `2>&1`, globbing or `$?`. Once a pipeline's last command exits, the rest
get 200ms and are then stopped, so `tail -f file | head -n 5` doesn't hang.
