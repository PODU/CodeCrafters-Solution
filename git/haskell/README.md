# Git in Haskell

A Haskell port of my take on the [CodeCrafters "Build your own Git"](https://app.codecrafters.io/courses/git/overview)
challenge. It reads and writes real Git objects, and can clone a repository from
GitHub over smart HTTP.

## Commands

You'll need GHC 9.8 and Stack (resolver `lts-23.18`).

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

| Module (`app/`) | What it does |
| --- | --- |
| `Repository` | The object database: `"<type> <size>\0<content>"`, zlib-compressed in `.git/objects/xx/yyyy...` |
| `Trees` | Tree objects: parsing, writing a directory as a tree (directories sort as if they ended in `/`), checkout |
| `Commits` | Commit objects |
| `Clone` | Smart HTTP: `GET info/refs?service=git-upload-pack`, then `POST git-upload-pack` with `want` lines |
| `Packfile` | Unpacks the packfile, including `OFS_DELTA` and `REF_DELTA` objects |
| `Index` | Writes `.git/index` after checkout, so `git status` sees a clean work tree |

Libraries: `zlib` (its `Internal` streaming API tells the pack reader exactly how many
compressed bytes each object used), `cryptonite` for SHA-1, and `http-client-tls`.

## Limits

- **No staging area:** `write-tree` snapshots the whole working directory directly.
- **Clone only:** no `fetch` or `push`; protocol v0 over HTTPS, public repositories only.
- **Submodules:** they're left as empty directories.
