"""Downloads pieces from several peers at once. Pieces sit in a shared queue
and each peer gets its own thread that takes the next one. If a peer fails,
its piece goes back in the queue for another peer, and that peer is dropped.
"""

import sys
import threading
import time
from collections import deque
from typing import BinaryIO

from app import tracker
from app.peer_connection import PeerConnection
from app.torrent import Torrent

_MAX_PEERS = 5


class Downloader:
    def __init__(self, torrent: Torrent, peers: list[tracker.Peer], with_extensions: bool) -> None:
        self._torrent = torrent
        self._peers = peers
        self._with_extensions = with_extensions

    def download_piece(self, index: int, output: str) -> None:
        self._download([index], output, 0)

    def download_all(self, output: str) -> None:
        self._download(list(range(len(self._torrent.piece_hashes))), output, -1)

    def _download(self, pieces: list[int], output: str, offset_override: int) -> None:
        """Writes each piece to the file as soon as it arrives. offset_override 0 puts
        everything at the start, for single-piece downloads. -1 puts each piece at
        its real place in the file."""
        if not self._peers:
            raise OSError("the tracker didn't give us any peers")

        job = _Job(deque(pieces), len(pieces), offset_override)
        with open(output, "wb") as file:
            job.file = file
            workers = [threading.Thread(target=self._work, args=(peer, job))
                       for peer in self._peers[:_MAX_PEERS]]
            for worker in workers:
                worker.start()
            for worker in workers:
                worker.join()

        if job.remaining > 0:
            raise OSError(f"every peer failed with {job.remaining} piece(s) still missing")

    def _work(self, peer: tracker.Peer, job: "_Job") -> None:
        torrent = self._torrent
        try:
            with PeerConnection.open(peer, torrent.info_hash, self._with_extensions) as connection:
                while job.remaining > 0:
                    try:
                        index = job.queue.popleft()
                    except IndexError:
                        # Wait rather than quit, so we notice when other workers have finished everything,
                        # or pick up a piece another worker gave back.
                        time.sleep(0.2)
                        continue
                    try:
                        piece = connection.download_piece(index, torrent.size_of_piece(index),
                                                          torrent.piece_hashes[index])
                        offset = job.offset_override if job.offset_override >= 0 else index * torrent.piece_length
                        job.write(piece, offset)
                    except BaseException:
                        job.queue.appendleft(index)  # someone else can have a go
                        raise
        except Exception as e:
            print(f"Giving up on peer {tracker.describe(peer)}: {e}", file=sys.stderr)


class _Job:
    """State the worker threads share."""

    def __init__(self, queue: deque[int], remaining: int, offset_override: int) -> None:
        self.queue = queue  # appends and pops at either end are thread-safe
        self.remaining = remaining
        self.offset_override = offset_override
        self.file: BinaryIO | None = None
        self._lock = threading.Lock()

    def write(self, piece: bytes, offset: int) -> None:
        # Seek and write together, so two threads can't interleave them.
        with self._lock:
            self.file.seek(offset)
            self.file.write(piece)
            self.remaining -= 1
