# grep in PHP, with a hand-written regex engine

A port of the CodeCrafters ["Build your own grep"](https://app.codecrafters.io/courses/grep/overview)
challenge, covering every stage and extension. No regex library is used. The code is in
`app/Regex.php` (the matcher), `app/Grep.php` (files and output) and `app/main.php` (options).

**Patterns:** literals, `.`, `\d \w \s \D \W \S` (ASCII), `[abc]`, `[^a-z]`, `^`, `$`,
`* + ? {n} {n,} {n,m}`, `(a|b)`, backreferences `\1`-`\9` (nested groups too).

**Options:** `-E` (always on), `-o`, `-r`, `-e PATTERN`, `--color=always|never|auto`. It searches
stdin, one file or several. With more than one file, or with `-r`, each line gets a `file:` prefix.

**Exit codes:** 0 if something matched, 1 if nothing did, 2 for an error (bad pattern, missing file).

```sh
echo "3 red and 3 red" | ./your_program.sh -E '(\d+) (\w+) and \1 \2'
./your_program.sh -r -E 'berry$' some/directory
```

Locally, `php app/main.php` works too.

Each node matches its piece of the line and then calls a continuation closure to match the rest. If that fails, the node tries its next option. UTF-8 is split into characters by hand, so mbstring is not required.

Like the Java original, `\b` is a literal `b`, not a word boundary, and when matches start at
the same place the first one the pattern reaches wins (so `(a|ab)` on `ab` matches `a`).
