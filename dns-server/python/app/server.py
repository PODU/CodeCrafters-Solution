import socket
import sys
import threading
from concurrent.futures import ThreadPoolExecutor

from app.forwarder import Forwarder
from app.message import CLASS_IN, TYPE_A, Header, Message, Question, ResourceRecord

# Handed out when there's no upstream server, or it had nothing for us.
PLACEHOLDER_ADDRESS = bytes([8, 8, 8, 8])
PLACEHOLDER_TTL = 60
NOT_IMPLEMENTED = 4
FORMAT_ERROR = 1


class Server:
    """Listens for DNS queries over UDP and answers each one on its own thread."""

    def __init__(self, forwarder: Forwarder | None) -> None:
        self.forwarder = forwarder  # None means answer everything ourselves

    def serve(self, port: int) -> None:
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
            sock.bind(("", port))
            print(f"Listening on UDP port {port}", flush=True)
            while True:
                try:
                    request, client = sock.recvfrom(4096)
                except ConnectionResetError:
                    # Windows reports an earlier reply bouncing (the client had gone) as a
                    # reset on the next receive. That means nothing for UDP, so carry on.
                    continue
                # Forwarding can take a while, so don't make other clients wait behind it.
                threading.Thread(target=self._respond, args=(sock, request, client), daemon=True).start()

    def _respond(self, sock: socket.socket, request: bytes, client: tuple[str, int]) -> None:
        try:
            reply = self.answer(request)
            if reply is not None:
                sock.sendto(reply, client)
        except OSError as e:
            print(f"Couldn't answer /{client[0]}:{client[1]}: {e}", file=sys.stderr, flush=True)

    def answer(self, request: bytes) -> bytes | None:
        """Builds the reply to one request, or returns None when it's too broken to reply to."""
        try:
            query = Message.parse(request)
        except ValueError:
            # We can still say "format error", as long as there's an ID to reply to.
            if len(request) < 2:
                return None
            id = (request[0] << 8) | request[1]
            return _reply(id, 0, False, FORMAT_ERROR, [], [])

        header = query.header
        if header.response:
            return None  # someone sent us a reply; answering it could start an endless back-and-forth
        if header.opcode != 0:
            # Only standard queries (opcode 0) are supported.
            return _reply(header.id, header.opcode, header.recursion_desired, NOT_IMPLEMENTED, query.questions, [])

        # Ask about every question at once, so that several questions take no
        # longer than one. The answers still go out in question order.
        answers: list[ResourceRecord] = []
        if query.questions:
            with ThreadPoolExecutor(max_workers=len(query.questions)) as executor:
                pending = [
                    executor.submit(self._answers_for, question, header.recursion_desired)
                    for question in query.questions
                ]
            for future in pending:
                try:
                    answers.extend(future.result())
                except Exception as e:
                    raise OSError("couldn't resolve a question") from e
        return _reply(header.id, 0, header.recursion_desired, 0, query.questions, answers)

    def _answers_for(self, question: Question, recursion_desired: bool) -> list[ResourceRecord]:
        if self.forwarder is not None:
            upstream = self.forwarder.resolve(question, recursion_desired)
            if upstream:
                return upstream
        # Nobody to ask, or they didn't know: answer A questions with a fixed address.
        if question.type == TYPE_A and question.question_class == CLASS_IN:
            return [ResourceRecord(question.name, TYPE_A, CLASS_IN, PLACEHOLDER_TTL, PLACEHOLDER_ADDRESS)]
        return []


def _reply(
    id: int,
    opcode: int,
    recursion_desired: bool,
    response_code: int,
    questions: list[Question],
    answers: list[ResourceRecord],
) -> bytes:
    header = Header(id, True, opcode, False, False, recursion_desired, False, response_code)
    return Message(header, questions, answers).to_bytes()
