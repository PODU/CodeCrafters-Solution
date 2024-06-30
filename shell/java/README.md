# A POSIX-ish shell in Java

My take on the [CodeCrafters "Build your own Shell"](https://app.codecrafters.io/courses/shell/overview)
challenge, including all of its extensions.

It does builtins, quoting, redirection, pipelines, background jobs, history,
tab completion (including `complete -C` scripts) and `$VAR` expansion.

## Running it

You'll need Java 26 and Maven. This is meant for Linux or macOS, because it relies
on `stty` for line editing and on Unix-style PATH lookups.

```sh
./your_program.sh
```

To have CodeCrafters test it, run `codecrafters submit`.

## Where things are

| File | What it does |
| --- | --- |
| `Shell` | The main loop, and the state builtins can change |
| `CommandParser` | Quotes, escapes, expansion and operators |
| `CommandRunner` | Starts programs and builtins and connects the pipes |
| `RunningPipeline` | Waits on or checks up on whatever was started |
| `Builtins` | `cd`, `echo`, `history` and friends |
| `JobTable` | Background job bookkeeping |
| `History` | Command history in memory and on disk |
| `LineEditor` | Reads keys, draws the line, handles arrows and TAB |
| `Completer` | Decides what TAB should do |
| `Terminal` | Flips raw mode on and off through `stty` |

## A few oddities

Java forced a couple of unusual decisions:

- A JVM can't change its own working directory, so `cd` only updates a value in
  `Shell`. Every child process and relative path gets resolved against it.
- There's no raw terminal API without native code, so `Terminal` shells out to `stty`.
  I wrote the line editor by hand instead of using JLine, because the challenge is
  picky about exactly when the bell rings and how matches are listed.

It's also not a complete shell. There's no `&&`, `;`, `<`, `2>&1`, globbing or `$?`.
A pipeline also doesn't wait as long as bash does: once its last command exits, the
others get 200ms and are then killed. Otherwise `tail -f file | head -n 5` could hang.
