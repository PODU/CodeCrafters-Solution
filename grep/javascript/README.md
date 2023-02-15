# grep in JavaScript, with a hand-written regex engine

A solution to the [CodeCrafters "Build your own grep"](https://app.codecrafters.io/courses/grep/overview)
challenge, base stages and all extensions. No `RegExp`: the matcher is in `app/regex.js`.

- `app/regex.js`: parser plus a backtracking, continuation-passing matcher.
  Literals, `.`, `\d \w \s \D \W \S`, `[...]` / `[^...]`, `^ $`, `* + ? {n} {n,} {n,m}`,
  `(a|b)`, backreferences `\1`-`\9`, including nested groups.
- `app/grep.js`: stdin, files, `-r`, `-o`, `--color=always|never|auto`.
- `app/main.js`: argument parsing. The search runs in a worker thread with a 256 MB stack,
  because the matcher recurses a few calls deep per character and Node's default stack
  overflows on lines of a few thousand characters.

```sh
echo -n "3 red and 3 red" | ./your_program.sh -E '(\d+) (\w+) and \1 \2'
./your_program.sh -r -E 'berry$' some/directory
```

Exit codes follow grep: 0 if something matched, 1 if nothing did, 2 on an error.

Lines are matched as Unicode code points, so `.` never splits a character. Lines that are
printed whole are written exactly as they came in.

Matching is leftmost-first like Perl, not POSIX leftmost-longest. `\w` and `\d` are ASCII
only, and `\b` means a literal `b`.
