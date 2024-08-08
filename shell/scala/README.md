# A POSIX-ish shell in Scala

A Scala port of my [CodeCrafters "Build your own Shell"](https://app.codecrafters.io/courses/shell/overview)
solution, covering the base stages and every extension.

It has builtins (`cd`, `complete`, `declare`, `echo`, `exit`, `history`, `jobs`, `pwd`,
`type`), quoting, `>`/`>>`/`2>` redirection, pipelines, background jobs, history with
arrow keys and `HISTFILE`, TAB completion (including `complete -C` scripts) and `$VAR`
expansion.

## Running it

You need Scala 3.9 and scala-cli. It targets Linux.

```sh
./your_program.sh
```

Run `codecrafters submit` to have CodeCrafters test it.

## Where things are

| File | What it does |
| --- | --- |
| `App.scala` | `main`, the main loop and the state builtins can change |
| `Parser.scala` | Quotes, escapes, expansion and operators |
| `Runner.scala` | Starts programs and builtins, connects the pipes, waits; job table |
| `Builtins.scala` | The builtins, PATH lookup and history |
| `Editor.scala` | Line editing, and raw mode through `stty` |
| `Completer.scala` | Decides what TAB should do |

The files are in `src/main/scala/codecrafters_shell/`. A JVM can't change its own working directory, so `cd` only updates a value in `Shell`, and
raw mode goes through `stty`.

No `&&`, `;`, `<`, `2>&1`, globbing or `$?`. Once a pipeline's last command exits, the rest
get 200ms and are then stopped, so `tail -f file | head -n 5` doesn't hang.
