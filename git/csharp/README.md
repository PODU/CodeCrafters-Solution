# Git in C#

A C# port of my CodeCrafters ["Build your own Git"](https://app.codecrafters.io/courses/git/overview)
solution. It reads and writes real Git objects and can clone a public repository over
smart HTTP. Nothing shells out to `git`.

## Commands

You'll need the .NET 9 SDK.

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
| `src/Program.cs` | Command-line parsing and output |
| `src/Repository.cs` | The object database: `"<type> <size>\0<content>"`, zlib-compressed in `.git/objects/xx/yyyy...`, named by SHA-1 |
| `src/Trees.cs` | Tree parsing, writing a directory as a tree (directories sort as if they ended in `/`), checkout |
| `src/Commits.cs` | Commit objects |
| `src/Clone.cs`, `src/PktLines.cs` | Smart HTTP: `GET info/refs?service=git-upload-pack`, then `POST git-upload-pack` with `want` lines |
| `src/Packfile.cs` | Unpacks the packfile, including `OFS_DELTA` and `REF_DELTA` objects |
| `src/GitIndex.cs` | Writes `.git/index` (v2) after checkout, so `git status` sees a clean work tree |

Objects in a pack are zlib streams laid end to end, so unpacking needs to know exactly how
many compressed bytes each one used. `ZLibStream` can't report that, so the pack reader uses
SharpZipLib's `Inflater` (`TotalIn`). Loose objects use the built-in `ZLibStream`.

## Limits

- **No staging area:** `write-tree` snapshots the whole working directory directly.
- **Clone only:** no `fetch` or `push`. Protocol v0 over HTTPS, no authentication, so only public repositories work.
- **Submodules** are left as empty directories.
