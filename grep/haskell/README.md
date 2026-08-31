# grep in Haskell, with a hand-written regex engine

A port of the CodeCrafters ["Build your own grep"](https://app.codecrafters.io/courses/grep/overview)
challenge, covering every stage and extension. No regex library is used. The code is in
`app/Regex.hs` (the matcher) and `app/Main.hs` (options, files, output).

**Patterns:** literals, `.`, `\d \w \s \D \W \S` (ASCII), `[abc]`, `[^a-z]`, `^`, `$`,
`* + ? {n} {n,} {n,m}`, `(a|b)`, backreferences `\1`-`\9` (nested groups too).

**Options:** `-E` (always on), `-o`, `-r`, `-e PATTERN`, `--color=always|never|auto`. It searches
stdin, one file or several. With more than one file, or with `-r`, each line gets a `file:` prefix.

**Exit codes:** 0 if something matched, 1 if nothing did, 2 for an error (bad pattern, missing file).

```sh
echo "3 red and 3 red" | ./your_program.sh -E '(\d+) (\w+) and \1 \2'
./your_program.sh -r -E 'berry$' some/directory
```

Locally, `stack build` works too.

The matcher returns the lazy list of every way each piece of the pattern can match, in preference order, and takes the first overall match. Laziness makes that the usual backtracking search. Captures live in each candidate, so a failed path never leaks them. Input is decoded as UTF-8 with a round-trip encoding, so invalid bytes pass through unchanged.

Like the Java original, `\b` is a literal `b`, not a word boundary, and when matches start at
the same place the first one the pattern reaches wins (so `(a|ab)` on `ab` matches `a`).
