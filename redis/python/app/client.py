"""Everything we track about one connection."""

import socket
import threading
from typing import Optional


class Client:
    def __init__(self, sock: Optional[socket.socket], authenticated: bool):
        # sock is None for internal work like replaying the AOF, where nobody's listening.
        self._sock = sock
        self._send_lock = threading.Lock()

        self.authenticated = authenticated
        self.username = "default"

        # Commands waiting for EXEC. None when we're not inside MULTI.
        self.queued_commands: Optional[list] = None
        # Set when something sent during MULTI couldn't be queued, which dooms the EXEC.
        self.transaction_rejected = False
        # Key to the version it had when WATCH was called.
        self.watched_versions: dict = {}
        # An ordered set of channel names.
        self.channels: dict = {}
        # For a replica connected to us: how far into our stream it says it has got.
        self.acknowledged_offset = 0

    def in_transaction(self) -> bool:
        return self.queued_commands is not None

    def is_subscribed(self) -> bool:
        return bool(self.channels)

    def send(self, data: bytes) -> None:
        """Locked because other connections write here too (PUBLISH, replication)."""
        if self._sock is None:
            return
        with self._send_lock:
            try:
                self._sock.sendall(data)
            except OSError:
                # The reading side will notice the broken connection and clean up.
                pass
