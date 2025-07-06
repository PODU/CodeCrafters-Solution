# Git in Rust

A Rust port of my [CodeCrafters "Build your own Git"](https://app.codecrafters.io/courses/git/overview)
solution. It reads and writes real Git objects and can clone a repository from GitHub,
leaving a `.git` directory that real `git` treats as a normal clone.

## Commands

You'll need Rust 1.96 (edition 2024) and Cargo.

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

| Module | What it does |
| --- | --- |
| `main.rs` | Argument handling and the plumbing commands |
| `objects.rs` | The object database: `"<type> <size>\0<content>"`, zlib-compressed in `.git/objects/xx/...`, named by SHA-1 |
| `tree.rs` | Tree objects: parsing, writing a directory as a tree (directories sort as if they ended in `/`), checkout |
| `commit.rs` | Commit objects |
| `pkt_line.rs`, `clone.rs` | Smart HTTP: `GET info/refs?service=git-upload-pack`, then `POST git-upload-pack` with `want` lines |
| `pack.rs` | Unpacks the packfile, including `OFS_DELTA` and `REF_DELTA` objects whose bases may be deltas too |
| `index.rs` | Writes `.git/index` after checkout, so `git status` sees a clean work tree |

Crates: `flate2` (zlib), `sha1`, `reqwest` (blocking, rustls), `chrono` (local UTC offset), `anyhow`.

## Limits

- **No staging area:** `write-tree` snapshots the whole working directory directly.
- **Clone only:** no `fetch` or `push`. Protocol v0 over HTTPS, no authentication, so only public repositories.
- **Submodules:** left as empty directories.
- The execute bit and symlinks are only honoured on Unix.
