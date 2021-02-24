# Git in C++

A C++23 port of my [CodeCrafters "Build your own Git"](https://app.codecrafters.io/courses/git/overview)
solution. It reads and writes real Git objects and can clone a repository from GitHub,
leaving a `.git` directory that real `git` treats as a normal clone.

## Commands

You'll need CMake, a C++23 compiler and vcpkg (`VCPKG_ROOT` set). Dependencies: zlib,
OpenSSL (SHA-1) and libcurl (listed in `vcpkg.json`).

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
| `main.cpp` | Argument handling and the plumbing commands |
| `repository` | The object database: `"<type> <size>\0<content>"`, zlib-compressed in `.git/objects/xx/...`, named by SHA-1 |
| `trees` | Tree objects: parsing, writing a directory as a tree (directories sort as if they ended in `/`), checkout |
| `commits` | Commit objects |
| `pkt_lines`, `clone` | Smart HTTP via libcurl: `GET info/refs?service=git-upload-pack`, then `POST git-upload-pack` with `want` lines |
| `packfile` | Unpacks the packfile, including `OFS_DELTA` and `REF_DELTA` objects whose bases may be deltas too |
| `index` | Writes `.git/index` after checkout, so `git status` sees a clean work tree |

Byte buffers are plain `std::string`s, which hold arbitrary bytes.

## Limits

- **No staging area:** `write-tree` snapshots the whole working directory directly.
- **Clone only:** no `fetch` or `push`. Protocol v0 over HTTPS, no authentication, so only public repositories.
- **Submodules:** left as empty directories.
- Targets Linux (uses `getpid` and `localtime_r`).
