import sys
from pathlib import Path

from .broker import Broker

PORT = 9092
DEFAULT_LOG_DIRECTORY = "/tmp/kraft-combined-logs"


def log_directory_from(properties_file: Path) -> Path:
    """Takes log.dirs from server.properties, the same place a real broker looks."""
    directories = DEFAULT_LOG_DIRECTORY
    if properties_file.is_file():
        for line in properties_file.read_text().splitlines():
            line = line.strip()
            if not line or line[0] in "#!":
                continue
            separator = min((i for i in (line.find("="), line.find(":")) if i >= 0), default=-1)
            if separator >= 0 and line[:separator].strip() == "log.dirs":
                directories = line[separator + 1:].strip() or DEFAULT_LOG_DIRECTORY
    # log.dirs can list several directories. We only ever use the first.
    return Path(directories.split(",")[0].strip())


def main():
    log_directory = Path(DEFAULT_LOG_DIRECTORY)
    if len(sys.argv) > 1:
        log_directory = log_directory_from(Path(sys.argv[1]))
    Broker(PORT, log_directory).run()


if __name__ == "__main__":
    main()
