# A POSIX-ish shell in Rust

A Rust port of my [CodeCrafters "Build your own Shell"](https://app.codecrafters.io/courses/shell/overview)
solution, covering the base stages and every extension.

It has builtins (`cd`, `complete`, `declare`, `echo`, `exit`, `history`, `jobs`, `pwd`,
`type`), quoting, `>`/`>>`/`2>` redirection, pipelines, background jobs, history with
arrow keys and `HISTFILE`, TAB completion (including `complete -C` scripts) and `$VAR`
expansion.

## Running it

You need Rust 1.96. Only the standard library is used. It targets Linux.

```sh
./your_program.sh
```

Run `codecrafters submit` to have CodeCrafters test it.

## Where things are

| File | What it does |
| --- | --- |
| `src/main.rs` | The main loop, the shell state, and the two libc calls std doesn't wrap |
| `src/parser.rs` | Quotes, escapes, expansion and operators |
| `src/runner.rs` | Starts programs, connects the pipes, waits; job table |
| `src/builtins.rs` | The builtins and the PATH lookup |
| `src/history.rs` | Command history in memory and on disk |
| `src/editor.rs` | Line editing, and raw mode through `stty` |
| `src/completer.rs` | Decides what TAB should do |

Builtins in a pipeline run on the main thread once every program has started, so what they
write always has a reader.

No `&&`, `;`, `<`, `2>&1`, globbing or `$?`. Once a pipeline's last command exits, the rest
get 200ms and are then stopped, so `tail -f file | head -n 5` doesn't hang.
