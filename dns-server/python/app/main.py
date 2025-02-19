import os
import re
import sys

from app.forwarder import Forwarder
from app.server import Server

DEFAULT_PORT = 2053

# What Java's Integer.parseInt accepts: an optional sign, then digits.
_DECIMAL = re.compile(r"[+-]?[0-9]+")


def main() -> None:
    args = sys.argv[1:]
    forwarder: Forwarder | None = None
    i = 0
    while i < len(args):
        if args[i] == "--resolver" and i + 1 < len(args):
            forwarder = _parse_forwarder(args[i + 1])
            i += 2
        else:
            print("usage: ./your_program.sh [--resolver <ip>:<port>]", file=sys.stderr)
            sys.exit(1)

    # PORT lets several copies run side by side when testing locally.
    port = int(os.environ.get("PORT", DEFAULT_PORT))
    try:
        Server(forwarder).serve(port)
    except OSError as e:
        print(f"Server stopped: {e}", file=sys.stderr)
        sys.exit(1)


def _parse_forwarder(address: str) -> Forwarder:
    """Parses "1.2.3.4:53". The port is split off at the last colon, and defaults to 53."""
    host, colon, port = address.rpartition(":")
    if not colon:
        return Forwarder(address, 53)
    if not _DECIMAL.fullmatch(port):
        raise ValueError(f'For input string: "{port}"')
    return Forwarder(host, int(port))


if __name__ == "__main__":
    main()
