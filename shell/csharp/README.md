# A POSIX-ish shell in C#

A C# port of my [CodeCrafters "Build your own Shell"](https://app.codecrafters.io/courses/shell/overview)
solution, covering the base stages and every extension.

It has builtins (`cd`, `complete`, `declare`, `echo`, `exit`, `history`, `jobs`, `pwd`,
`type`), quoting, `>`/`>>`/`2>` redirection, pipelines, background jobs, history with
arrow keys and `HISTFILE`, TAB completion (including `complete -C` scripts) and `$VAR`
expansion.

## Running it

You need .NET 10. It targets Linux.

```sh
./your_program.sh
```

Run `codecrafters submit` to have CodeCrafters test it.

## Where things are

| File | What it does |
| --- | --- |
| `src/Program.cs` | `Main`, the main loop and the state builtins can change |
| `src/Parser.cs` | Quotes, escapes, expansion and operators |
| `src/Runner.cs` | Starts programs, copies data between them, waits; job table |
| `src/Builtins.cs` | The builtins, PATH lookup and history |
| `src/Editor.cs` | Line editing, completion, and raw mode through `stty` |

.NET can't hand a file descriptor to a child process, so redirections and pipes are streamed
through the shell.

No `&&`, `;`, `<`, `2>&1`, globbing or `$?`. Once a pipeline's last command exits, the rest
get 200ms and are then stopped, so `tail -f file | head -n 5` doesn't hang.
