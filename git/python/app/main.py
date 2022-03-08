import sys
from pathlib import Path

from . import commits, trees
from .clone import clone, default_directory_for
from .repository import GitError, GitObject, Repository, hash_object


def main() -> None:
    args = sys.argv[1:]
    if not args:
        print("usage: ./your_program.sh <command> [<args>]", file=sys.stderr)
        sys.exit(1)

    repository = Repository(Path.cwd())
    command = args[0]
    try:
        match command:
            case "init":
                repository.init("main")
                print("Initialized git directory")
            case "cat-file":
                cat_file(repository, args[1], args[2])
            case "hash-object":
                content = Path(args[-1]).read_bytes()
                print(repository.write("blob", content) if args[1] == "-w" else hash_object("blob", content))
            case "ls-tree":
                tree = repository.read(args[-1])
                if tree.type != "tree":
                    raise GitError("not a tree object")
                print_tree(tree, names_only=args[1] == "--name-only")
            case "write-tree":
                # An empty work tree still has a tree: the empty one, as in git.
                print(trees.write_tree(repository, repository.work_tree) or repository.write("tree", b""))
            case "commit-tree":
                commit_tree(repository, args[1:])
            case "clone":
                target = Path(args[2] if len(args) > 2 else default_directory_for(args[1])).absolute()
                clone(args[1], target)
            case _:
                print(f"Unknown command: {command}", file=sys.stderr)
                sys.exit(1)
    except (GitError, OSError) as e:
        print(f"fatal: {e}", file=sys.stderr)
        sys.exit(128)  # what git itself exits with on fatal errors


def cat_file(repository: Repository, flag: str, sha: str) -> None:
    obj = repository.read(sha)
    match flag:
        case "-t":
            print(obj.type)
        case "-s":
            print(len(obj.content))
        case "-p" if obj.type == "tree":
            print_tree(obj, names_only=False)
        case "-p":
            # No newline of our own: blob contents come out exactly as stored.
            sys.stdout.buffer.write(obj.content)
            sys.stdout.buffer.flush()
        case _:
            raise GitError(f"unknown cat-file option {flag}")


def print_tree(tree: GitObject, names_only: bool) -> None:
    out = sys.stdout.buffer
    for entry in trees.parse(tree.content):
        if names_only:
            out.write(entry.name + b"\n")
        else:
            # The stored mode for a directory is 40000, but ls-tree pads it to six digits.
            out.write(f"{entry.mode:0>6} {entry.type} {entry.sha}\t".encode() + entry.name + b"\n")
    out.flush()


def commit_tree(repository: Repository, args: list[str]) -> None:
    """commit-tree <tree> [-p <parent>]... -m <message>"""
    tree = args[0]
    parents: list[str] = []
    messages: list[str] = []
    rest = iter(args[1:])
    for flag in rest:
        if flag == "-p":
            parents.append(next(rest))
        elif flag == "-m":
            messages.append(next(rest))  # several -m flags become separate paragraphs, the way git does it
    print(commits.commit(repository, tree, parents, "\n\n".join(messages)))


if __name__ == "__main__":
    main()
