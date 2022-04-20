"""Entry point: python -m app.main [--port N] [--dir D --dbfilename F] [--appendonly yes] [--replicaof "host port"]"""

import sys

from .commands import Commands
from .config import Config
from .database import Database
from .server import Server


def main() -> None:
    config = Config.from_args(sys.argv[1:])
    commands = Commands(Database(), config)
    commands.restore_persisted_data()
    try:
        Server(config, commands).run()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
