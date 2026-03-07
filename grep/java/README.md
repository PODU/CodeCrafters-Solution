# grep in Java, with a hand-written regex engine

My take on the [CodeCrafters "Build your own grep"](https://app.codecrafters.io/courses/grep/overview)
challenge, including all of its extensions. Nothing here uses `java.util.regex`. The
matcher is written from scratch in `Regex.java`.

## What it supports

**Patterns:**

| Kind | Syntax |
| --- | --- |
| Literals and wildcard | `a`, `.` |
| Character classes | `\d`, `\w`, `\s` and their opposites `\D`, `\W`, `\S` |
| Groups of characters | `[abc]`, `[^abc]`, `[a-z]` |
| Anchors | `^`, `$` |
| Quantifiers | `*`, `+`, `?`, `{n}`, `{n,}`, `{n,m}` |
| Alternation | `(cat\|dog)` |
| Backreferences | `\1` through `\9`, including nested groups |

**Options:**

| Option | What it does |
| --- | --- |
| `-o` | Prints only the matched text |
| `-r` | Searches a directory recursively |
| `--color=always\|never\|auto` | Highlights matches |

You can search stdin, one file or several. With several files, each line gets a `file:` prefix.

## Running it

You'll need Java 25 and Maven.

```sh
echo "3 red and 3 red" | ./your_program.sh -E '(\d+) (\w+) and \1 \2'
./your_program.sh -r -E 'berry$' some/directory
```

The exit codes are the same as grep's:

| Code | Meaning |
| --- | --- |
| 0 | Something matched |
| 1 | Nothing matched |
| 2 | An error, such as a bad pattern or a missing file |

## How the matcher works

The pattern is parsed into a small tree of nodes. Each node matches its piece of the
line and then calls a *continuation* to match the rest. If that fails, the node tries
its next option. That one idea handles everything:

- **Greedy quantifiers:** they take as much as they can, then give it back one character at a time.
- **Alternation:** options are tried left to right.
- **Backreferences:** a group records what it matched before the rest of the pattern runs, and undoes that if the attempt fails.

Like most backtracking engines, including Java's own, some patterns take quadratic or
worse time on long lines. One example is `a*b` against a long run of `a`s with no
`b`. Recursion goes one level per character, so the search runs on a thread with a
large stack, and long lines don't overflow it.

## Deliberate differences from GNU grep

- **Which match wins:** when several matches start at the same place, the first one the pattern reaches wins, as in Perl, Python and Go. POSIX's longest match doesn't apply, so `(a|ab)` on `ab` matches `a`.
- **Word boundaries:** `\b` and `\B` aren't supported. They mean a literal `b` and `B`.
- **ASCII only:** `\w` and `\d` cover ASCII characters only.
