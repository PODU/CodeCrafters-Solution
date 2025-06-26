"""Listens for clients and answers their requests. Each connection gets its own
thread, and requests on one connection are answered in order."""

import socket
import struct
import sys
import threading
from dataclasses import dataclass
from pathlib import Path

from . import api_keys, api_versions, describe_topic_partitions, fetch, produce
from .cluster_metadata import ClusterMetadata
from .wire import WireReader, WireWriter


@dataclass
class Request:
    """Every request starts with this header (version 2), then the API's own body."""
    api_key: int
    api_version: int
    correlation_id: int
    client_id: str | None
    body: WireReader


class UnsupportedApiKey(Exception):
    pass


class Broker:
    def __init__(self, port: int, log_directory: Path):
        self.port = port
        self.log_directory = log_directory

    def run(self) -> None:
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as listener:
            # The tester restarts us often, so don't trip over the old socket.
            listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            listener.bind(("0.0.0.0", self.port))
            listener.listen()
            while True:
                conn, _ = listener.accept()
                threading.Thread(target=self._serve, args=(conn,), daemon=True).start()

    def _serve(self, conn: socket.socket) -> None:
        with conn:
            try:
                while True:
                    size_bytes = _recv_exactly(conn, 4)
                    if size_bytes is None:
                        return  # the client hung up between requests, which is how connections normally end
                    (size,) = struct.unpack(">i", size_bytes)
                    message = _recv_exactly(conn, size)
                    if message is None:
                        raise EOFError("connection closed mid-request")
                    response = self._respond(_parse_header(message))
                    conn.sendall(struct.pack(">i", len(response)) + response)
            except Exception as e:  # noqa: BLE001 - one bad connection must not take the broker down
                print(f"Dropping a connection: {e!r}", file=sys.stderr)

    def _respond(self, request: Request) -> bytes:
        """The response without its size prefix: the response header, then the body."""
        response = WireWriter().int32(request.correlation_id)
        match request.api_key:
            # ApiVersions always uses the old response header with no tagged fields, so
            # that even a client that doesn't know which versions we speak can read it.
            case api_keys.API_VERSIONS:
                response.raw(api_versions.respond(request))
            case api_keys.DESCRIBE_TOPIC_PARTITIONS:
                metadata = ClusterMetadata.load(self.log_directory)
                response.empty_tagged_fields().raw(describe_topic_partitions.respond(request, metadata))
            case api_keys.FETCH:
                metadata = ClusterMetadata.load(self.log_directory)
                response.empty_tagged_fields().raw(fetch.respond(request, metadata, self.log_directory))
            case api_keys.PRODUCE:
                metadata = ClusterMetadata.load(self.log_directory)
                response.empty_tagged_fields().raw(produce.respond(request, metadata, self.log_directory))
            case _:
                raise UnsupportedApiKey(f"unsupported API key {request.api_key}")
        return response.to_bytes()


def _parse_header(message: bytes) -> Request:
    reader = WireReader(message)
    api_key = reader.int16()
    api_version = reader.int16()
    correlation_id = reader.int32()
    client_id = reader.nullable_string()
    reader.skip_tagged_fields()
    return Request(api_key, api_version, correlation_id, client_id, reader)


def _recv_exactly(conn: socket.socket, count: int) -> bytes | None:
    """Reads exactly count bytes, or returns None if the peer closed before sending any."""
    if count < 0:
        raise ValueError(f"negative message size {count}")
    buf = bytearray()
    while len(buf) < count:
        chunk = conn.recv(count - len(buf))
        if not chunk:
            if not buf:
                return None
            raise EOFError("connection closed mid-message")
        buf += chunk
    return bytes(buf)
