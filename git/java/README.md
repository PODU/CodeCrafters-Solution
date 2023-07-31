# Git in Java

My take on the [CodeCrafters "Build your own Git"](https://app.codecrafters.io/courses/git/overview)
challenge. It reads and writes real Git objects, and can clone a repository from
GitHub. Real `git` treats the result as a normal clone: `git status` and `git fsck`
both come back clean.

## Commands

You'll need Java 25 and Maven.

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

| File | What it does |
| --- | --- |
| `Repository` | The object database (see below) |
| `Trees` | Tree objects: parsing, writing a directory as a tree, and checking a tree out |
| `Commits` | Commit objects |
| `Clone`, `PktLines` | Git's smart HTTP protocol (see below) |
| `Packfile` | Unpacks the packfile (see below) |
| `Index` | Writes `.git/index` after checkout, so `git status` sees a clean work tree |

**`Repository`:** each object is stored as `"<type> <size>\0<content>"`, zlib-compressed
in `.git/objects/xx/yyyy...`. The file name is the SHA-1 of the uncompressed bytes.

**`Trees`:** entries are sorted the way Git sorts them, with directory names compared
as if they ended in `/`. So `foo.txt` comes before the directory `foo`. Modes are read
from the file system, but the execute bit is only trusted on file systems with Unix
permissions. That matches Git on Windows.

**`Clone`, `PktLines`:** the clone first lists the refs with
`GET info/refs?service=git-upload-pack`. It then POSTs `want` lines to
`git-upload-pack` and receives a packfile.

**`Packfile`:** it handles plain objects and both kinds of delta. A delta builds an
object out of copy and insert instructions applied to a base object. That base can be
named by its offset in the pack (`OFS_DELTA`) or by its hash (`REF_DELTA`), and can
itself be a delta.

## Limits

- **No staging area:** `write-tree` snapshots the whole working directory directly.
- **Clone only:** there's no `fetch` or `push`. Clone uses protocol v0 over HTTPS, with no authentication, so only public repositories work.
- **Submodules:** they're left as empty directories.
