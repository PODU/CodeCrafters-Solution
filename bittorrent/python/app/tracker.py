"""Asks an HTTP tracker which peers have the torrent."""

import socket
import urllib.error
import urllib.request
from urllib.parse import quote

from app import bencode
from app.peer_connection import OUR_PEER_ID_TEXT

Peer = tuple[str, int]


def peers(tracker_url: str | None, info_hash: bytes, bytes_left: int) -> list[Peer]:
    if tracker_url is None:
        raise ValueError("there's no tracker URL to ask")
    # The info hash is binary, so it's percent-encoded byte by byte. Only unreserved characters stay as they are.
    query = (f"info_hash={quote(info_hash, safe='')}"
             f"&peer_id={OUR_PEER_ID_TEXT}"
             f"&port=6881&uploaded=0&downloaded=0"
             f"&left={bytes_left}"
             f"&compact=1")
    url = tracker_url + ("&" if "?" in tracker_url else "?") + query

    try:
        with urllib.request.urlopen(url, timeout=20) as response:  # follows redirects
            status = response.status
            body = response.read()
    except urllib.error.HTTPError as e:
        raise OSError(f"tracker answered with HTTP {e.code}") from None
    if status != 200:
        raise OSError(f"tracker answered with HTTP {status}")

    answer = bencode.decode(body)
    reason = answer.get(b"failure reason")
    if isinstance(reason, bytes):
        raise OSError(f"tracker refused: {reason.decode('utf-8', 'replace')}")
    return _decode_compact_peers(answer[b"peers"])


def _decode_compact_peers(compact: bytes) -> list[Peer]:
    """Compact format: 6 bytes per peer, a 4-byte IPv4 address then a 2-byte big-endian port."""
    return [
        (socket.inet_ntoa(compact[i:i + 4]), int.from_bytes(compact[i + 4:i + 6], "big"))
        for i in range(0, len(compact) - 5, 6)
    ]


def describe(peer: Peer) -> str:
    return f"{peer[0]}:{peer[1]}"
