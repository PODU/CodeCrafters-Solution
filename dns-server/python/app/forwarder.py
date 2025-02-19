import random
import socket
import time

from app.message import Header, Message, Question, ResourceRecord

# Clients usually give up after about two seconds, so leave time to answer them anyway.
TIMEOUT_SECONDS = 1.0


class Forwarder:
    """
    Passes questions on to another DNS server. That server only answers
    messages with a single question in them, so each question goes on its own.
    """

    def __init__(self, host: str, port: int) -> None:
        if not 0 <= port <= 0xFFFF:
            raise ValueError(f"port out of range: {port}")
        # Look the server up once, now. If that fails, each query fails instead of the whole program.
        try:
            info = socket.getaddrinfo(host.removeprefix("[").removesuffix("]"), port, type=socket.SOCK_DGRAM)[0]
            self.upstream: tuple[int, tuple] | None = (info[0], info[4])
        except socket.gaierror:
            self.upstream = None
        self.host = host
        self.port = port

    def resolve(self, question: Question, recursion_desired: bool) -> list[ResourceRecord] | None:
        """The upstream server's answers to one question, or None if it never replied."""
        if self.upstream is None:
            raise OSError(f"unresolved address {self.host}:{self.port}")
        family, address = self.upstream

        # A fresh ID for each query, so a late reply to some earlier query can't be mistaken for this one.
        id = random.randrange(0x10000)
        query = Message(Header(id, False, 0, False, False, recursion_desired, False, 0), [question])

        # Each query gets its own socket, so replies can't get mixed up between threads.
        with socket.socket(family, socket.SOCK_DGRAM) as sock:
            sock.sendto(query.to_bytes(), address)
            deadline = time.monotonic() + TIMEOUT_SECONDS
            while time.monotonic() < deadline:
                # Stray packets don't get to stretch the wait past the deadline.
                sock.settimeout(max(0.001, deadline - time.monotonic()))
                try:
                    packet, _ = sock.recvfrom(4096)
                except TimeoutError:
                    return None
                except ConnectionResetError:
                    # Windows reports the query bouncing (nothing listening upstream) as a
                    # reset. Treat it like a lost packet and keep waiting.
                    continue
                try:
                    reply = Message.parse(packet)
                except ValueError:
                    continue
                if reply.header.response and reply.header.id == id:
                    return reply.answers
            return None
