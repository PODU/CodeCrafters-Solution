# grep in Python, with a hand-written regex engine

A solution to the [CodeCrafters "Build your own grep"](https://app.codecrafters.io/courses/grep/overview)
challenge, base stages and all extensions. No `re` module: the matcher is in `app/matcher.py`.

- `app/matcher.py`: parser plus a backtracking, continuation-passing matcher.
  Literals, `.`, `\d \w \s \D \W \S`, `[...]` / `[^...]`, `^ $`, `* + ? {n} {n,} {n,m}`,
  `(a|b)`, backreferences `\1`-`\9`, including nested groups.
- `app/grep.py`: stdin, files, `-r`, `-o`, `--color=always|never|auto`.
- `app/main.py`: argument parsing. The search runs on a thread with a large stack and a
  raised recursion limit, because the matcher recurses a few levels per character.

```sh
echo -n "3 red and 3 red" | ./your_program.sh -E '(\d+) (\w+) and \1 \2'
./your_program.sh -r -E 'berry$' some/directory
```

Exit codes follow grep: 0 if something matched, 1 if nothing did, 2 on an error.

Input is decoded as UTF-8 with `surrogateescape`, so `.` never splits a character, and
bytes that aren't valid UTF-8 are printed back unchanged.

Matching is leftmost-first like Perl, not POSIX leftmost-longest. `\w` and `\d` are ASCII
only, and `\b` means a literal `b`.
