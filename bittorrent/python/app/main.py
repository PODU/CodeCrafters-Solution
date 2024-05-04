import json
import sys

from app import bencode, tracker
from app.downloader import Downloader
from app.magnet import Magnet
from app.peer_connection import PeerConnection
from app.torrent import Torrent, null_if_none

# Magnet links don't tell us the file size, but trackers want a "left" value, and any non-zero one does.
_UNKNOWN_LENGTH = 999


def main() -> None:
    args = sys.argv[1:]
    if len(args) < 2:
        print("Usage: ./your_program.sh <command> [args...]", file=sys.stderr)
        sys.exit(1)

    # Lines end in "\n" even on Windows, and text is UTF-8 whatever the console's code page.
    sys.stdout.reconfigure(encoding="utf-8", newline="\n")

    try:
        match args[0]:
            case "decode":
                print(_to_json(bencode.decode(args[1].encode("utf-8", "surrogateescape"))))
            case "info":
                print(Torrent.from_file(args[1]).describe())
            case "peers":
                torrent = Torrent.from_file(args[1])
                for peer in tracker.peers(torrent.tracker_url, torrent.info_hash, torrent.length):
                    print(tracker.describe(peer))
            case "handshake":
                torrent = Torrent.from_file(args[1])
                with PeerConnection.open(_parse_peer(args[2]), torrent.info_hash, False) as connection:
                    print(f"Peer ID: {connection.remote_peer_id.hex()}")
            case "download_piece":
                torrent = Torrent.from_file(args[3])
                _downloader_for(torrent, False).download_piece(int(args[4]), args[2])
            case "download":
                torrent = Torrent.from_file(args[3])
                _downloader_for(torrent, False).download_all(args[2])
            case "magnet_parse":
                magnet = Magnet.parse(args[1])
                print(f"Tracker URL: {null_if_none(magnet.tracker_url)}")
                print(f"Info Hash: {magnet.info_hash.hex()}")
            case "magnet_handshake":
                _magnet_handshake(Magnet.parse(args[1]))
            case "magnet_info":
                print(_magnet_torrent(Magnet.parse(args[1])).describe())
            case "magnet_download_piece":
                torrent = _magnet_torrent(Magnet.parse(args[3]))
                _downloader_for(torrent, True).download_piece(int(args[4]), args[2])
            case "magnet_download":
                torrent = _magnet_torrent(Magnet.parse(args[3]))
                _downloader_for(torrent, True).download_all(args[2])
            case _:
                print(f"Unknown command: {args[0]}", file=sys.stderr)
                sys.exit(1)
    except (OSError, ValueError) as e:
        print(f"Error: {e}", file=sys.stderr)
        sys.exit(1)


def _downloader_for(torrent: Torrent, with_extensions: bool) -> Downloader:
    peers = tracker.peers(torrent.tracker_url, torrent.info_hash, torrent.length)
    return Downloader(torrent, peers, with_extensions)


def _magnet_handshake(magnet: Magnet) -> None:
    for peer in tracker.peers(magnet.tracker_url, magnet.info_hash, _UNKNOWN_LENGTH):
        try:
            with PeerConnection.open(peer, magnet.info_hash, True) as connection:
                connection.exchange_extension_handshakes()
                print(f"Peer ID: {connection.remote_peer_id.hex()}")
                if connection.remote_metadata_extension_id is not None:
                    print(f"Peer Metadata Extension ID: {connection.remote_metadata_extension_id}")
                return
        except OSError as e:
            print(f"Skipping peer {tracker.describe(peer)}: {e}", file=sys.stderr)
    raise OSError("couldn't complete a handshake with any peer")


def _magnet_torrent(magnet: Magnet) -> Torrent:
    """Turns a magnet link into a full torrent by asking peers for the info dictionary, one peer at a time."""
    for peer in tracker.peers(magnet.tracker_url, magnet.info_hash, _UNKNOWN_LENGTH):
        try:
            with PeerConnection.open(peer, magnet.info_hash, True) as connection:
                connection.exchange_extension_handshakes()
                return Torrent.from_info(magnet.tracker_url, connection.fetch_metadata(magnet.info_hash),
                                         magnet.info_hash)
        except OSError as e:
            print(f"Skipping peer {tracker.describe(peer)}: {e}", file=sys.stderr)
    raise OSError("no peer would give us the torrent's metadata")


def _parse_peer(text: str) -> tuple[str, int]:
    host, _, port = text.rpartition(":")
    return host, int(port)


def _to_json(value) -> str:
    """Prints a decoded value as compact JSON, the way the Java version's Gson does: byte strings become text."""
    text = json.dumps(_jsonable(value), ensure_ascii=False, separators=(",", ":"))
    # Gson also escapes the two Unicode line separators, which json.dumps leaves alone.
    return text.replace("\u2028", "\\u2028").replace("\u2029", "\\u2029")


def _jsonable(value):
    match value:
        case bytes():
            return value.decode("utf-8", "replace")
        case list():
            return [_jsonable(item) for item in value]
        case dict():
            # Keys in byte order, as bencode stores them.
            return {key.decode("utf-8", "replace"): _jsonable(item) for key, item in sorted(value.items())}
        case _:
            return value


if __name__ == "__main__":
    main()
