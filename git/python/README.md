# Git in Python

A Python port of my [CodeCrafters "Build your own Git"](https://app.codecrafters.io/courses/git/overview)
solution. It reads and writes real Git objects and can clone a repository from GitHub,
leaving a `.git` directory that real `git` treats as a normal clone: `git status` and
`git fsck` both come back clean.

## Commands

You'll need Python 3.14 and [uv](https://docs.astral.sh/uv/) (the code itself runs on 3.10+).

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

Each object is stored as `"<type> <size>\0<content>"`, zlib-compressed in
`.git/objects/xx/yyyy...` and named by the SHA-1 of the uncompressed bytes. Tree
entries sort the way git sorts them, with directory names compared as if they ended
in `/`.

| File (in `app/`) | What it does |
| --- | --- |
| `main.py` | Argument handling and the plumbing commands |
| `repository.py` | The object database |
| `trees.py` | Tree objects: parsing, writing a directory as a tree, checkout |
| `commits.py` | Commit objects |
| `pkt_lines.py`, `clone.py` | Smart HTTP: `GET info/refs?service=git-upload-pack`, then `POST git-upload-pack` with `want` lines |
| `packfile.py` | Unpacks the packfile, including `OFS_DELTA` and `REF_DELTA` objects |
| `index.py` | Writes `.git/index` after checkout, so `git status` sees a clean work tree |

Standard library only: `zlib`, `hashlib`, `urllib.request`.

## Limits

- **No staging area:** `write-tree` snapshots the whole working directory directly.
- **Clone only:** no `fetch` or `push`. Protocol v0 over HTTPS, no authentication, so only public repositories.
- **Submodules:** left as empty directories.
- The execute bit is ignored on Windows, as git does there.
