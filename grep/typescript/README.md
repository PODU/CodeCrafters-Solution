# grep in TypeScript, with a hand-written regex engine

A solution to the [CodeCrafters "Build your own grep"](https://app.codecrafters.io/courses/grep/overview)
challenge, base stages and all extensions. No `RegExp`: the matcher is in `app/regex.ts`.

- `app/regex.ts`: parser plus a backtracking, continuation-passing matcher.
  Literals, `.`, `\d \w \s \D \W \S`, `[...]` / `[^...]`, `^ $`, `* + ? {n} {n,} {n,m}`,
  `(a|b)`, backreferences `\1`-`\9`, including nested groups.
- `app/grep.ts`: stdin, files, `-r`, `-o`, `--color=always|never|auto`.
- `app/main.ts`: argument parsing.

It runs on Bun as the starter does, and uses only `node:` APIs, so
`node --experimental-strip-types app/main.ts` works too.

```sh
echo -n "3 red and 3 red" | ./your_program.sh -E '(\d+) (\w+) and \1 \2'
./your_program.sh -r -E 'berry$' some/directory
```

Exit codes follow grep: 0 if something matched, 1 if nothing did, 2 on an error.

Lines are matched as Unicode code points, so `.` never splits a character. A repeat of a
single character test, such as `.*` or `\d+`, is counted in a loop rather than by recursion,
so long lines don't overflow the stack. Other repeats, such as `(ab)*`, still recurse once per
repetition.

Matching is leftmost-first like Perl, not POSIX leftmost-longest. `\w` and `\d` are ASCII
only, and `\b` means a literal `b`.
