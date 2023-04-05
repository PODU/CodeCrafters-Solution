# grep in Ruby, with a hand-written regex engine

A port of the CodeCrafters ["Build your own grep"](https://app.codecrafters.io/courses/grep/overview)
challenge, covering every stage and extension. No regex library is used. The code is in
`app/regex.rb` (the matcher), `app/grep.rb` (files and output) and `app/main.rb` (options).

**Patterns:** literals, `.`, `\d \w \s \D \W \S` (ASCII), `[abc]`, `[^a-z]`, `^`, `$`,
`* + ? {n} {n,} {n,m}`, `(a|b)`, backreferences `\1`-`\9` (nested groups too).

**Options:** `-E` (always on), `-o`, `-r`, `-e PATTERN`, `--color=always|never|auto`. It searches
stdin, one file or several. With more than one file, or with `-r`, each line gets a `file:` prefix.

**Exit codes:** 0 if something matched, 1 if nothing did, 2 for an error (bad pattern, missing file).

```sh
echo "3 red and 3 red" | ./your_program.sh -E '(\d+) (\w+) and \1 \2'
./your_program.sh -r -E 'berry$' some/directory
```

Locally, `bundle exec ruby app/main.rb` works too.

Each node matches its piece of the line and then calls a continuation lambda to match the rest. If that fails, the node tries its next option. Lines are matched as arrays of UTF-8 characters. A repeat of a single character test, such as `.*` or `\d+`, is counted in a loop. Anything else, such as `(ab)*` or a long sequence, recurses about once per character, so it can exhaust the Ruby VM stack on a line of many thousands of characters. That is reported as an error (exit 2). Raise `RUBY_THREAD_VM_STACK_SIZE` if that ever matters.

Like the Java original, `\b` is a literal `b`, not a word boundary, and when matches start at
the same place the first one the pattern reaches wins (so `(a|ab)` on `ab` matches `a`).
