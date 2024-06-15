import socket
import sys
import threading

from app.request import BadRequest, Request
from app.response import Response
from app.routes import Routes, accepts_gzip

# How long a kept-alive connection may sit idle before we close it.
IDLE_TIMEOUT_SECONDS = 30


class Server:
    """Accepts TCP connections and serves HTTP requests on them, one thread per connection."""

    def __init__(self, routes: Routes) -> None:
        self.routes = routes

    def serve(self, port: int) -> None:
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as server_socket:
            # The tester restarts the program often. Without SO_REUSEADDR, binding
            # can fail while the previous run's sockets are still winding down.
            server_socket.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            server_socket.bind(("", port))
            server_socket.listen()
            print(f"Listening on port {port}", flush=True)
            while True:
                connection, _ = server_socket.accept()
                threading.Thread(target=self._handle_connection, args=(connection,), daemon=True).start()

    def _handle_connection(self, connection: socket.socket) -> None:
        try:
            with connection, connection.makefile("rb") as reader:
                connection.settimeout(IDLE_TIMEOUT_SECONDS)
                while True:
                    try:
                        request = Request.read(reader)
                    except BadRequest as e:
                        Response(e.status).header("Connection", "close").write_to(connection, True)
                        return
                    if request is None:
                        return  # the client hung up

                    keep_alive = request.keep_alive()
                    try:
                        response = self.routes.handle(request)
                        if response.has_body() and accepts_gzip(request):
                            response.gzip()
                    except OSError as e:
                        print(f"Error handling {request.method} {request.target}: {e}", file=sys.stderr)
                        response = Response(500)
                    if not keep_alive:
                        response.header("Connection", "close")
                    elif request.version == "HTTP/1.0":
                        response.header("Connection", "keep-alive")  # 1.0 clients need to be told it stays open
                    response.write_to(connection, request.method != "HEAD")
                    if not keep_alive:
                        return
        except TimeoutError:
            pass  # Nothing came in for a while, so let the connection go.
        except OSError:
            pass  # The client went away mid-request or mid-response. Nothing to tell them.
