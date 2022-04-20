"""Accepts connections and gives each one its own thread."""

import re
import socket
import threading

from .client import Client
from .replica_link import ReplicaLink
from .resp import RespReader


class Server:
    def __init__(self, config, commands):
        self._config = config
        self._commands = commands

    def run(self) -> None:
        listener = _listen(self._config.port)
        with listener:
            replica_of = self._config.replica_of
            if replica_of is not None:
                host, port = re.split(r"\s+", replica_of.strip())[:2]
                link = ReplicaLink(host, int(port), self._config.port, self._commands)
                _start_thread(link.run)

            while True:
                sock, _ = listener.accept()
                _start_thread(self._serve, sock)

    def _serve(self, sock: socket.socket) -> None:
        client = None
        try:
            with sock:
                sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
                client = Client(sock, self._commands.acl.passwordless_login())
                reader = RespReader(sock.makefile("rb"))
                while True:
                    command = reader.read_command()
                    if command is None:
                        break
                    if not command:
                        continue
                    reply = self._commands.handle(client, command)
                    if reply is not None:
                        client.send(reply)
        except Exception:
            # A client vanishing mid-command is routine. Just let it go.
            pass
        finally:
            if client is not None:
                self._commands.disconnected(client)


def _listen(port: int) -> socket.socket:
    # The tester restarts us constantly; create_server sets SO_REUSEADDR on POSIX.
    if socket.has_dualstack_ipv6():
        try:
            return socket.create_server(("", port), family=socket.AF_INET6, dualstack_ipv6=True, backlog=128)
        except OSError:
            pass
    return socket.create_server(("", port), backlog=128)


def _start_thread(target, *args) -> None:
    threading.Thread(target=target, args=args, daemon=True).start()
