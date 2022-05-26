# Git in C

A C port of my [CodeCrafters "Build your own Git"](https://app.codecrafters.io/courses/git/overview)
solution. It reads and writes real Git objects and can clone a repository from GitHub,
leaving a `.git` directory that real `git` treats as a normal clone: `git status` and
`git fsck` both come back clean.

## Commands

You'll need a C23 compiler, CMake and vcpkg (OpenSSL, zlib and libcurl).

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

| File (in `src/`) | What it does |
| --- | --- |
| `main.c` | Argument handling and the plumbing commands |
| `repository.c` | The object database |
| `trees.c` | Tree objects: parsing, writing a directory as a tree, checkout |
| `commits.c` | Commit objects |
| `pktline.c`, `clone.c` | Smart HTTP: `GET info/refs?service=git-upload-pack`, then `POST git-upload-pack` with `want` lines |
| `packfile.c` | Unpacks the packfile, including `OFS_DELTA` and `REF_DELTA` objects |
| `index.c` | Writes `.git/index` after checkout, so `git status` sees a clean work tree |
| `util.c` | Growable buffers, `die()`, files and hex |

Libraries: OpenSSL (`SHA1()`), zlib, libcurl. Errors go through `die()`, which prints `fatal: ...` and exits 128 the way git does.

## Limits

- **No staging area:** `write-tree` snapshots the whole working directory directly.
- **Clone only:** no `fetch` or `push`. Protocol v0 over HTTPS, no authentication, so only public repositories.
- **Submodules:** left as empty directories.
- The execute bit is ignored on Windows, as git does there.
