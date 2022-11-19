import java.io.BufferedOutputStream
import java.io.IOException
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.Socket

/** Accepts connections and gives each one its own thread. */
class Server(private val config: Config, private val commands: Commands) {
    fun run() {
        ServerSocket().use { listener ->
            // The tester restarts us constantly, and this stops "address already in use".
            listener.reuseAddress = true
            listener.bind(InetSocketAddress(config.port))

            config.replicaOf?.let { replicaOf ->
                val (host, port) = replicaOf.trim().split(Regex("\\s+"))
                startThread(ReplicaLink(host, port.toInt(), config.port, commands))
            }

            while (true) {
                val socket = listener.accept()
                startThread { serve(socket) }
            }
        }
    }

    private fun serve(socket: Socket) {
        var client: Client? = null
        try {
            socket.use {
                socket.tcpNoDelay = true
                val connection = Client(BufferedOutputStream(socket.getOutputStream()), commands.acl.passwordlessLogin())
                client = connection
                val reader = RespReader(socket.getInputStream())
                while (true) {
                    val command = reader.readCommand() ?: break
                    if (command.isEmpty()) continue
                    commands.handle(connection, command)?.let { connection.send(it) }
                }
            }
        } catch (e: IOException) {
            // A client vanishing mid-command is routine. Just let it go.
        } catch (e: RuntimeException) {
            // Same for a garbled request.
        } finally {
            client?.let { commands.disconnected(it) }
        }
    }

    private fun startThread(task: Runnable) {
        Thread(task).apply { isDaemon = true }.start()
    }
}
