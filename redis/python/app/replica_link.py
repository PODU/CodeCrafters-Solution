"""The replica's side: connect to the master, do the handshake, then apply whatever it sends."""

import socket

from . import resp
from .client import Client
from .replication import is_get_ack
from .resp import RespReader


class ReplicaLink:
    def __init__(self, master_host: str, master_port: int, our_port: int, commands):
        self._master_host = master_host
        self._master_port = master_port
        self._our_port = our_port
        self._commands = commands

    def run(self) -> None:
        try:
            with socket.create_connection((self._master_host, self._master_port)) as sock:
                sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
                reader = RespReader(sock.makefile("rb"))

                # Each step waits for the master's answer before moving on.
                sock.sendall(resp.bulk_array(["PING"]))
                reader.read_line()
                sock.sendall(resp.bulk_array(["REPLCONF", "listening-port", str(self._our_port)]))
                reader.read_line()
                sock.sendall(resp.bulk_array(["REPLCONF", "capa", "psync2"]))
                reader.read_line()
                sock.sendall(resp.bulk_array(["PSYNC", "?", "-1"]))
                reader.read_line()  # +FULLRESYNC <id> <offset>
                self._commands.load_snapshot(reader.read_snapshot())

                self._follow_master(Client(sock, True), reader)
        except (OSError, EOFError, ValueError) as e:
            print("Lost the connection to the master: %s" % e, flush=True)

    def _follow_master(self, master: Client, reader: RespReader) -> None:
        """Apply the master's writes without replying, except to GETACK (how many bytes so far?)."""
        processed = 0
        while True:
            before = reader.bytes_read
            command = reader.read_command()
            if command is None:
                return
            if is_get_ack(command):
                # The answer leaves out this GETACK itself, which is still being processed.
                master.send(resp.bulk_array(["REPLCONF", "ACK", str(processed)]))
            elif command:
                self._commands.execute_from_master(master, command)
            processed += reader.bytes_read - before
