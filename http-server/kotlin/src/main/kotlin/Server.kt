import java.io.IOException
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.Socket
import java.net.SocketTimeoutException
import kotlin.concurrent.thread

/** Accepts TCP connections and serves HTTP requests on them, one thread per connection. */
class Server(private val routes: Routes) {

    fun serve(port: Int) {
        ServerSocket().use { serverSocket ->
            // The tester restarts the program often. Without SO_REUSEADDR, binding
            // can fail while the previous run's sockets are still winding down.
            serverSocket.reuseAddress = true
            serverSocket.bind(InetSocketAddress(port))
            println("Listening on port $port")
            while (true) {
                val socket = serverSocket.accept()
                thread { handleConnection(socket) }
            }
        }
    }

    private fun handleConnection(socket: Socket) {
        try {
            socket.use {
                socket.soTimeout = IDLE_TIMEOUT_MILLIS
                val input = socket.getInputStream().buffered()
                val out = socket.getOutputStream().buffered()
                while (true) {
                    val request = try {
                        Request.read(input)
                    } catch (e: Request.BadRequest) {
                        Response(e.status).header("Connection", "close").writeTo(out, true)
                        return
                    }
                    if (request == null) {
                        return // the client hung up
                    }

                    val keepAlive = request.keepAlive
                    val response = try {
                        routes.handle(request).also {
                            if (it.hasBody && Routes.acceptsGzip(request)) {
                                it.gzip()
                            }
                        }
                    } catch (e: IOException) {
                        System.err.println("Error handling ${request.method} ${request.target}: ${e.message}")
                        Response(500)
                    }
                    if (!keepAlive) {
                        response.header("Connection", "close")
                    } else if (request.version == "HTTP/1.0") {
                        response.header("Connection", "keep-alive") // 1.0 clients need to be told it stays open
                    }
                    response.writeTo(out, request.method != "HEAD")
                    if (!keepAlive) {
                        return
                    }
                }
            }
        } catch (idle: SocketTimeoutException) {
            // Nothing came in for a while, so let the connection go.
        } catch (e: IOException) {
            // The client went away mid-request or mid-response. Nothing to tell them.
        }
    }

    private companion object {
        /** How long a kept-alive connection may sit idle before we close it. */
        const val IDLE_TIMEOUT_MILLIS = 30_000
    }
}
