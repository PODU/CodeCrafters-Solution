# Git in Kotlin

A Kotlin port of my CodeCrafters ["Build your own Git"](https://app.codecrafters.io/courses/git/overview)
solution. It reads and writes real Git objects and can clone a public repository over
smart HTTP. Everything comes from the JDK (`java.util.zip`, `MessageDigest`,
`java.net.http`), with no extra dependencies, and nothing shells out to `git`.

## Commands

You'll need Kotlin 2.3 and a JDK (24 per `app/build.gradle.kts`), plus Gradle for the first build.

```sh
./your_program.sh init
./your_program.sh hash-object -w file.txt
./your_program.sh cat-file -p <hash>              # -t for the type, -s for the size
./your_program.sh ls-tree [--name-only] <tree>
./your_program.sh write-tree                      # snapshot the working directory
./your_program.sh commit-tree <tree> -p <parent> -m "message"
./your_program.sh clone https://github.com/<user>/<repo> [directory]
```

## How it fits together

All sources are in `app/src/main/kotlin/`.

| File | What it does |
| --- | --- |
| `App.kt` | Command-line parsing and output |
| `Repository.kt` | The object database: `"<type> <size>\0<content>"`, zlib-compressed in `.git/objects/xx/yyyy...`, named by SHA-1 |
| `Trees.kt` | Tree parsing, writing a directory as a tree (directories sort as if they ended in `/`), checkout |
| `Commits.kt` | Commit objects |
| `Clone.kt`, `PktLines.kt` | Smart HTTP: `GET info/refs?service=git-upload-pack`, then `POST git-upload-pack` with `want` lines |
| `Packfile.kt` | Unpacks the packfile, including `OFS_DELTA` and `REF_DELTA` objects |
| `GitIndex.kt` | Writes `.git/index` (v2) after checkout, so `git status` sees a clean work tree |

## Limits

- **No staging area:** `write-tree` snapshots the whole working directory directly.
- **Clone only:** no `fetch` or `push`. Protocol v0 over HTTPS, no authentication, so only public repositories work.
- **Submodules** are left as empty directories.
