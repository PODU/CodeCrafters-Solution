# Git in Elixir

An Elixir port of my take on the [CodeCrafters "Build your own Git"](https://app.codecrafters.io/courses/git/overview)
challenge. It reads and writes real Git objects, and can clone a repository from
GitHub over smart HTTP. It uses only OTP: `:crypto` for SHA-1, `:zlib`, and `:httpc`.

## Commands

You'll need Elixir 1.19 (built as an escript by `mix escript.build`).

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

| Module (`lib/`) | What it does |
| --- | --- |
| `CLI` | Parses the command line and prints results |
| `Git.Repository` | The object database: `"<type> <size>\0<content>"`, zlib-compressed in `.git/objects/xx/yyyy...` |
| `Git.Trees` | Tree objects: parsing, writing a directory as a tree (directories sort as if they ended in `/`), checkout |
| `Git.Commits` | Commit objects |
| `Git.Clone`, `Git.PktLine` | Smart HTTP: `GET info/refs?service=git-upload-pack`, then `POST git-upload-pack` with `want` lines |
| `Git.Packfile` | Unpacks the packfile, including `OFS_DELTA` and `REF_DELTA` objects |
| `Git.Index` | Writes `.git/index` after checkout, so `git status` sees a clean work tree |

**Finding where each packed object ends:** a pack doesn't store compressed lengths, and
Erlang's `:zlib` doesn't say how much input it consumed. So `Git.Packfile` inflates the
object, then finds the end of its zlib stream by looking for the stream's trailer (the
Adler-32 checksum of the output) and checking that the bytes up to it decompress cleanly.

## Limits

- **No staging area:** `write-tree` snapshots the whole working directory directly.
- **Clone only:** no `fetch` or `push`; protocol v0 over HTTPS, public repositories only.
- **Submodules:** they're left as empty directories.
