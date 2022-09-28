![progress-banner](https://codecrafters.io/landing/images/default_progress_banners/grep.png)

# grep in C, with a hand-written regex engine

A solution to the [CodeCrafters "Build your own grep"](https://app.codecrafters.io/courses/grep/overview)
challenge, covering all base stages and every extension. No `regex.h`: the matcher is in `src/regex.c`.

## Supported

- **Patterns:** literals, `.`, `\d \w \s` and `\D \W \S`, `[abc]`, `[^abc]`, `[a-z]`, `^`, `$`,
  `*`, `+`, `?`, `{n}`, `{n,}`, `{n,m}`, alternation `(a|b)`, backreferences `\1`-`\9` (nested groups too).
- **Options:** `-E` (accepted, always on), `-o`, `-r`, `-e PATTERN`, `--color=always|never|auto`.
- **Input:** stdin, one or more files (`file:` prefix when there are several), or directories with `-r`.
- **Exit codes:** 0 matched, 1 no match, 2 error (bad pattern, missing file, bad option).

## Running

```sh
echo -n "3 red and 3 red" | ./your_program.sh -E '(\d+) (\w+) and \1 \2'
./your_program.sh -r -E 'berry$' some/directory/
```

`your_program.sh` builds with CMake (C23) into `build/`.

## Layout

- `src/regex.c`, `src/regex.h`: parser and backtracking matcher, plus UTF-8 decoding.
- `src/main.c`: options, reading files and directories, printing and highlighting.

## Notes

- The matcher is continuation-passing. C has no closures, so "what comes next" is a linked list
  of small frames on the C stack. Greedy quantifiers, alternation and backreferences all come
  from backtracking through those frames.
- Leftmost-first semantics, as in Perl and Go: `(a|ab)` on `ab` matches `a`.
- `\b` and `\B` are not word boundaries. They mean a literal `b` and `B`.
- `\d`, `\w` and `\s` are ASCII only. Text is matched by Unicode code point, so `.` matches all of `ø`.
- Recursion goes a few frames deep per character, so a line of tens of thousands of characters can
  exhaust the default 8 MB stack with patterns like `a*`.
