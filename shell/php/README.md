# A POSIX-ish shell in PHP

A PHP port of my [CodeCrafters "Build your own Shell"](https://app.codecrafters.io/courses/shell/overview)
solution, covering the base stages and every extension.

It has builtins (`cd`, `complete`, `declare`, `echo`, `exit`, `history`, `jobs`, `pwd`,
`type`), quoting, `>`/`>>`/`2>` redirection, pipelines, background jobs, history with
arrow keys and `HISTFILE`, TAB completion (including `complete -C` scripts) and `$VAR`
expansion.

## Running it

You need PHP 8.5 with `pcntl`. It targets Linux.

```sh
./your_program.sh
```

Run `codecrafters submit` to have CodeCrafters test it.

## Where things are

| File | What it does |
| --- | --- |
| `app/main.php` | The main loop, and the state builtins can change |
| `app/Parser.php` | Quotes, escapes, expansion and operators |
| `app/Runner.php` | Starts programs, connects the pipes, waits; job table |
| `app/Builtins.php` | The builtins and the PATH lookup |
| `app/History.php` | Command history in memory and on disk |
| `app/Output.php` | Where builtin output goes |
| `app/Editor.php` | Line editing, and raw mode through `stty` |
| `app/Completer.php` | Decides what TAB should do |

PHP has no threads, so a builtin inside a pipeline runs to completion first, and its output is
handed to the next command in one go.

No `&&`, `;`, `<`, `2>&1`, globbing or `$?`. Once a pipeline's last command exits, the rest
get 200ms and are then stopped, so `tail -f file | head -n 5` doesn't hang.
