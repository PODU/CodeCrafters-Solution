import sys
import threading

from .grep import Grep
from .matcher import PatternError, Regex

USAGE = "Usage: ./your_program.sh [-E] [-o] [-r] [--color=WHEN] PATTERN [FILE...]"


def fail(message=None):
    if message:
        print(f"grep: {message}", file=sys.stderr)
    print(USAGE, file=sys.stderr)
    sys.exit(2)


def parse_args(args):
    options = {"only_matching": False, "recursive": False, "color": "never"}
    pattern = None
    files = []
    options_over = False
    i = 0
    while i < len(args):
        arg = args[i]
        if options_over or not arg.startswith("-") or arg == "-":
            if pattern is None:
                pattern = arg
            else:
                files.append(arg)
        elif arg == "--":
            options_over = True
        elif arg.startswith("--color"):
            when = arg[len("--color="):] if arg.startswith("--color=") else "auto"
            if when not in ("always", "never", "auto"):
                fail(f"invalid argument '{when}' for '--color'")
            options["color"] = when
        elif arg == "-e" and i + 1 < len(args):
            i += 1
            pattern = args[i]
        else:
            # Short flags can be bunched together, as in -oE.
            for flag in arg[1:]:
                if flag == "E":
                    pass  # extended syntax is the only kind we speak
                elif flag == "o":
                    options["only_matching"] = True
                elif flag == "r":
                    options["recursive"] = True
                else:
                    fail(f"invalid option -- '{flag}'")
        i += 1
    if pattern is None:
        fail()
    return pattern, files, options


def main():
    pattern, files, options = parse_args(sys.argv[1:])
    try:
        regex = Regex(pattern)
    except PatternError as e:
        print(f"grep: {e}", file=sys.stderr)
        sys.exit(2)

    # The matcher recurses a few levels per character, so give it room for long lines.
    sys.setrecursionlimit(1_000_000)
    try:
        threading.stack_size(512 * 1024 * 1024)
    except ValueError:
        threading.stack_size(255 * 1024 * 1024)  # Windows caps thread stacks below 256 MiB
    result = []
    worker = threading.Thread(target=lambda: result.append(Grep(regex, **options).run(files)))
    worker.start()
    worker.join()
    sys.exit(result[0] if result else 2)


if __name__ == "__main__":
    main()
