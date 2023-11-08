import java.io.BufferedInputStream;
import java.io.BufferedOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.InetSocketAddress;
import java.net.ServerSocket;
import java.net.Socket;
import java.net.SocketTimeoutException;

/** Accepts TCP connections and serves HTTP requests on them, one virtual thread per connection. */
final class Server {
    /** How long a kept-alive connection may sit idle before we close it. */
    private static final int IDLE_TIMEOUT_MILLIS = 30_000;

    private final Routes routes;

    Server(Routes routes) {
        this.routes = routes;
    }

    void serve(int port) throws IOException {
        try (ServerSocket listener = new ServerSocket()) {
            // The tester restarts the program often. Without SO_REUSEADDR, binding
            // can fail while the previous run's sockets are still winding down.
            listener.setReuseAddress(true);
            listener.bind(new InetSocketAddress(port));
            System.out.println("Listening on port " + port);
            while (true) {
                Socket socket = listener.accept();
                Thread.startVirtualThread(() -> handle(socket));
            }
        }
    }

    private void handle(Socket socket) {
        try (socket) {
            socket.setSoTimeout(IDLE_TIMEOUT_MILLIS);
            InputStream in = new BufferedInputStream(socket.getInputStream());
            OutputStream out = new BufferedOutputStream(socket.getOutputStream());
            while (true) {
                Request request;
                try {
                    request = Request.read(in);
                } catch (Request.BadRequest e) {
                    new Response(e.status).header("Connection", "close").writeTo(out, true);
                    return;
                }
                if (request == null) {
                    return; // the client hung up
                }

                boolean keepAlive = request.keepAlive();
                Response response;
                try {
                    response = routes.handle(request);
                    if (response.hasBody() && Routes.acceptsGzip(request)) {
                        response.gzip();
                    }
                } catch (IOException e) {
                    System.err.println("Error handling " + request.method() + " " + request.target() + ": " + e.getMessage());
                    response = new Response(500);
                }
                if (!keepAlive) {
                    response.header("Connection", "close");
                } else if (request.version().equals("HTTP/1.0")) {
                    response.header("Connection", "keep-alive"); // 1.0 clients need to be told it stays open
                }
                response.writeTo(out, !request.method().equals("HEAD"));
                if (!keepAlive) {
                    return;
                }
            }
        } catch (SocketTimeoutException idle) {
            // Nothing came in for a while, so let the connection go.
        } catch (IOException e) {
            // The client went away mid-request or mid-response. Nothing to tell them.
        }
    }
}
