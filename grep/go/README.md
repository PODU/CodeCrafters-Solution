# grep in Go, with a hand-written regex engine

A solution to the [CodeCrafters "Build your own grep"](https://app.codecrafters.io/courses/grep/overview)
challenge, base stages and all extensions. No `regexp` package: the matcher is in `app/regex.go`.

- `app/regex.go`: parser plus a backtracking, continuation-passing matcher.
  Literals, `.`, `\d \w \s \D \W \S`, `[...]` / `[^...]`, `^ $`, `* + ? {n} {n,} {n,m}`,
  `(a|b)`, backreferences `\1`-`\9`, including nested groups.
- `app/grep.go`: stdin, files, `-r`, `-o`, `--color=always|never|auto`.
- `app/main.go`: argument parsing.

```sh
echo -n "3 red and 3 red" | ./your_program.sh -E '(\d+) (\w+) and \1 \2'
./your_program.sh -r -E 'berry$' some/directory
```

Exit codes follow grep: 0 if something matched, 1 if nothing did, 2 on an error.

Lines are matched as runes, so `.` never splits a UTF-8 character. Bytes that aren't valid
UTF-8 are printed back unchanged. Goroutine stacks grow as needed, so long lines don't
overflow the matcher's recursion.

Matching is leftmost-first like Perl, not POSIX leftmost-longest. `\w` and `\d` are ASCII
only, and `\b` means a literal `b`.
