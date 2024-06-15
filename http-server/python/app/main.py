import os
import sys

from app.routes import Routes
from app.server import Server

DEFAULT_PORT = 4221


def main() -> None:
    args = sys.argv[1:]
    directory: str | None = None
    i = 0
    while i < len(args):
        if args[i] == "--directory" and i + 1 < len(args):
            directory = args[i + 1]
            i += 2
        else:
            print("usage: ./your_program.sh [--directory <dir>]", file=sys.stderr)
            sys.exit(1)

    # PORT lets several copies run side by side when testing locally.
    port = int(os.environ.get("PORT", DEFAULT_PORT))
    try:
        Server(Routes(directory)).serve(port)
    except OSError as e:
        print(f"Server stopped: {e}", file=sys.stderr)
        sys.exit(1)


if __name__ == "__main__":
    main()
