# grep in Kotlin, with a hand-written regex engine

A solution to the [CodeCrafters "Build your own grep"](https://app.codecrafters.io/courses/grep/overview)
challenge, base stages and all extensions. Nothing here uses `kotlin.text.Regex` or
`java.util.regex`: the matcher is in `app/src/main/kotlin/Pattern.kt`.

- `Pattern.kt`: parser plus a backtracking, continuation-passing matcher over code points.
  Literals, `.`, `\d \w \s \D \W \S`, `[...]` / `[^...]`, `^ $`, `* + ? {n} {n,} {n,m}`,
  `(a|b)`, backreferences `\1`-`\9`, including nested groups.
- `Grep.kt`: stdin, files, `-r`, `-o`, `--color=always|never|auto`.
- `App.kt`: argument parsing. The search runs on a thread with a large stack.

```sh
echo -n "3 red and 3 red" | ./your_program.sh -E '(\d+) (\w+) and \1 \2'
./your_program.sh -r -E 'berry$' some/directory
```

Exit codes follow grep: 0 if something matched, 1 if nothing did, 2 on an error.

Matching is leftmost-first like Perl, not POSIX leftmost-longest. `\w` and `\d` are ASCII
only, and `\b` means a literal `b`.
