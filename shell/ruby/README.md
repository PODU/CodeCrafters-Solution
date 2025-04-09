# A POSIX-ish shell in Ruby

A Ruby port of my [CodeCrafters "Build your own Shell"](https://app.codecrafters.io/courses/shell/overview)
solution, covering the base stages and every extension.

It has builtins (`cd`, `complete`, `declare`, `echo`, `exit`, `history`, `jobs`, `pwd`,
`type`), quoting, `>`/`>>`/`2>` redirection, pipelines, background jobs, history with
arrow keys and `HISTFILE`, TAB completion (including `complete -C` scripts) and `$VAR`
expansion.

## Running it

You need Ruby 4.0 and Bundler. It targets Linux.

```sh
./your_program.sh
```

Run `codecrafters submit` to have CodeCrafters test it.

## Where things are

| File | What it does |
| --- | --- |
| `app/main.rb` | The main loop, and the state builtins can change |
| `app/parser.rb` | Quotes, escapes, expansion and operators |
| `app/runner.rb` | Starts programs and builtins, connects the pipes, waits; job table |
| `app/builtins.rb` | The builtins and the PATH lookup |
| `app/history.rb` | Command history in memory and on disk |
| `app/editor.rb` | Line editing, and raw mode through `stty` |
| `app/completer.rb` | Decides what TAB should do |

No `&&`, `;`, `<`, `2>&1`, globbing or `$?`. Once a pipeline's last command exits, the rest
get 200ms and are then stopped, so `tail -f file | head -n 5` doesn't hang.
