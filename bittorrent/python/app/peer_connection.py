"""One TCP connection to one peer, speaking the BitTorrent peer protocol (BEP 3) and the extension protocol (BEP 10)."""

import secrets
import socket
import struct
from dataclasses import dataclass

from app import bencode
from app.torrent import sha1


def _random_peer_id() -> str:
    alphabet = "abcdefghijklmnopqrstuvwxyz0123456789"
    tag = "-PY0001-"  # a client tag, as the common peer ID convention suggests
    return tag + "".join(secrets.choice(alphabet) for _ in range(20 - len(tag)))


# Picked once per run. Letters and digits only, so it can go into the tracker URL as-is.
OUR_PEER_ID_TEXT = _random_peer_id()
_OUR_PEER_ID = OUR_PEER_ID_TEXT.encode("ascii")

_PROTOCOL = b"BitTorrent protocol"
_BLOCK_SIZE = 16 * 1024
_MAX_PENDING_REQUESTS = 5

# The ID we ask peers to use when they send us ut_metadata messages. Any value from 1 to 255 works.
_OUR_METADATA_EXTENSION_ID = 16

_CHOKE = 0
_UNCHOKE = 1
_INTERESTED = 2
_BITFIELD = 5
_REQUEST = 6
_PIECE = 7
_EXTENDED = 20


@dataclass(frozen=True)
class Message:
    id: int
    payload: bytes


class PeerConnection:
    def __init__(self, sock: socket.socket) -> None:
        self._socket = sock
        self._in = sock.makefile("rb")
        self.remote_peer_id = b""
        self._remote_supports_extensions = False
        self.remote_metadata_extension_id: int | None = None  # None if the peer doesn't support ut_metadata
        self._saw_bitfield = False
        self._choked = True
        self._sent_interested = False

    @staticmethod
    def open(peer: tuple[str, int], info_hash: bytes, with_extensions: bool) -> "PeerConnection":
        """Connects and does the opening handshake. With extensions on, we also say we speak BEP 10."""
        sock = socket.create_connection(peer, timeout=10)
        try:
            sock.settimeout(30)  # a peer that goes quiet this long isn't coming back
            connection = PeerConnection(sock)
            connection._handshake(info_hash, with_extensions)
            return connection
        except BaseException:
            sock.close()
            raise

    def __enter__(self) -> "PeerConnection":
        return self

    def __exit__(self, *exc) -> None:
        self.close()

    def close(self) -> None:
        self._in.close()
        self._socket.close()

    def _handshake(self, info_hash: bytes, with_extensions: bool) -> None:
        reserved = bytearray(8)
        if with_extensions:
            reserved[5] = 0x10  # bit 20 from the right says "I support the extension protocol"
        self._socket.sendall(bytes([len(_PROTOCOL)]) + _PROTOCOL + bytes(reserved) + info_hash + _OUR_PEER_ID)

        protocol_length = self._read_exact(1)[0]
        protocol = self._in.read(protocol_length)
        their_reserved = self._in.read(8)
        their_info_hash = self._in.read(20)
        self.remote_peer_id = self._in.read(20)
        if protocol != _PROTOCOL or len(self.remote_peer_id) != 20:
            raise ConnectionError("peer didn't answer with a BitTorrent handshake")
        if their_info_hash != info_hash:
            raise ConnectionError("peer is serving a different torrent")
        self._remote_supports_extensions = (their_reserved[5] & 0x10) != 0

    def exchange_extension_handshakes(self) -> None:
        """Waits for the peer's bitfield, then trades extension handshakes if the
        peer supports them. Afterwards we know which ID it wants for ut_metadata."""
        while not self._saw_bitfield:
            self._next_message()
        if not self._remote_supports_extensions:
            return
        dictionary = bencode.encode({"m": {"ut_metadata": _OUR_METADATA_EXTENSION_ID}})
        self._send(_EXTENDED, b"\x00" + dictionary)
        while self.remote_metadata_extension_id is None:
            self._next_message()

    def fetch_metadata(self, info_hash: bytes) -> dict:
        """Asks for the torrent's info dictionary over ut_metadata (BEP 9), and checks it against the info hash."""
        if self.remote_metadata_extension_id is None:
            raise ConnectionError("peer doesn't support the metadata extension")
        request = bencode.encode({"msg_type": 0, "piece": 0})
        self._send(_EXTENDED, bytes([self.remote_metadata_extension_id & 0xFF]) + request)

        while True:
            message = self._next_message()
            if message.id != _EXTENDED or message.payload[0] != _OUR_METADATA_EXTENSION_ID:
                continue
            # The payload is a bencoded header, and the metadata itself follows straight after it.
            body = message.payload[1:]
            header, header_end = bencode.decode_prefix(body)
            if header.get(b"msg_type") != 1:
                raise ConnectionError("peer rejected our metadata request")
            metadata = body[header_end:]
            if sha1(metadata) != info_hash:
                raise ConnectionError("metadata from peer doesn't match the info hash")
            return bencode.decode(metadata)

    def download_piece(self, index: int, size: int, expected_hash: bytes) -> bytes:
        """Downloads one piece in 16 KiB blocks, keeping a few requests in flight, and checks its hash."""
        if not self._sent_interested:
            self._send(_INTERESTED, b"")
            self._sent_interested = True
        while self._choked:
            self._next_message()

        piece = bytearray(size)
        view = memoryview(piece)
        block_count = (size + _BLOCK_SIZE - 1) // _BLOCK_SIZE
        requested = 0
        received = 0
        while received < block_count:
            # Asking for one block at a time means a round trip per block. A few at once keeps the pipe full.
            while requested < block_count and requested - received < _MAX_PENDING_REQUESTS:
                begin = requested * _BLOCK_SIZE
                self._send(_REQUEST, struct.pack(">III", index, begin, min(_BLOCK_SIZE, size - begin)))
                requested += 1

            message = self._next_message()
            if message.id == _CHOKE:
                raise ConnectionError("peer choked us mid-piece")
            if message.id != _PIECE:
                continue
            piece_index, begin = struct.unpack_from(">II", message.payload)
            if piece_index == index:
                block = message.payload[8:]
                view[begin:begin + len(block)] = block  # raises if the block doesn't fit the piece
                received += 1

        if sha1(bytes(piece)) != expected_hash:
            raise ConnectionError(f"piece {index} failed its hash check")
        return bytes(piece)

    def _next_message(self) -> Message:
        """Reads the next message, skipping keep-alives, and keeps track of the
        state messages (choke, unchoke, bitfield, extension handshake) along the way."""
        while True:
            (length,) = struct.unpack(">i", self._read_exact(4))
            if length == 0:
                continue  # keep-alive
            message_id = self._read_exact(1)[0]
            payload = self._read_exact(length - 1)  # TCP may hand over a block in pieces, so read until we have it all

            match message_id:
                case 0:  # _CHOKE
                    self._choked = True
                case 1:  # _UNCHOKE
                    self._choked = False
                case 5:  # _BITFIELD
                    self._saw_bitfield = True
                case 20:  # _EXTENDED
                    if payload and payload[0] == 0:
                        self._remember_extension_ids(payload)
            return Message(message_id, payload)

    def _remember_extension_ids(self, payload: bytes) -> None:
        handshake = bencode.decode(payload[1:])
        extensions = handshake.get(b"m", {})
        extension_id = extensions.get(b"ut_metadata")
        if isinstance(extension_id, int):
            self.remote_metadata_extension_id = extension_id

    def _send(self, message_id: int, payload: bytes) -> None:
        self._socket.sendall(struct.pack(">IB", len(payload) + 1, message_id) + payload)

    def _read_exact(self, count: int) -> bytes:
        data = self._in.read(count)
        if len(data) != count:
            raise ConnectionError("peer closed the connection")
        return data
