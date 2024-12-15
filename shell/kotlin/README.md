# A POSIX-ish shell in Kotlin

A Kotlin port of my [CodeCrafters "Build your own Shell"](https://app.codecrafters.io/courses/shell/overview)
solution, covering the base stages and every extension.

It has builtins (`cd`, `complete`, `declare`, `echo`, `exit`, `history`, `jobs`, `pwd`,
`type`), quoting, `>`/`>>`/`2>` redirection, pipelines, background jobs, history with
arrow keys and `HISTFILE`, TAB completion (including `complete -C` scripts) and `$VAR`
expansion.

## Running it

You need Kotlin 2.3 and Gradle. It targets Linux.

```sh
./your_program.sh
```

Run `codecrafters submit` to have CodeCrafters test it.

## Where things are

| File | What it does |
| --- | --- |
| `App.kt` | `main`, the main loop and the state builtins can change |
| `Parser.kt` | Quotes, escapes, expansion and operators |
| `Runner.kt` | Starts programs and builtins, connects the pipes, waits; job table |
| `Builtins.kt` | The builtins and the PATH lookup |
| `History.kt` | Command history in memory and on disk |
| `Editor.kt` | Line editing, and raw mode through `stty` |
| `Completer.kt` | Decides what TAB should do |

The files are in `app/src/main/kotlin/`. A JVM can't change its own working directory, so `cd` only updates a value in `Shell`, and
raw mode goes through `stty`.

No `&&`, `;`, `<`, `2>&1`, globbing or `$?`. Once a pipeline's last command exits, the rest
get 200ms and are then stopped, so `tail -f file | head -n 5` doesn't hang.
