import java.io.IOException
import java.net.InetSocketAddress
import kotlin.system.exitProcess

private const val DEFAULT_PORT = 2053

/** ./your_program.sh [--resolver <ip>:<port>] */
fun main(args: Array<String>) {
    var forwarder: Forwarder? = null
    var i = 0
    while (i < args.size) {
        if (args[i] == "--resolver" && i + 1 < args.size) {
            forwarder = Forwarder(parseAddress(args[i + 1]))
            i += 2
        } else {
            System.err.println("usage: ./your_program.sh [--resolver <ip>:<port>]")
            exitProcess(1)
        }
    }

    // PORT lets several servers run side by side locally; CodeCrafters always uses 2053.
    val port = System.getenv("PORT")?.toInt() ?: DEFAULT_PORT
    try {
        Server(forwarder).serve(port)
    } catch (e: IOException) {
        System.err.println("Server stopped: ${e.message}")
        exitProcess(1)
    }
}

/** "1.2.3.4:53". The port is split off at the last colon. */
private fun parseAddress(address: String): InetSocketAddress {
    val colon = address.lastIndexOf(':')
    if (colon < 0) {
        return InetSocketAddress(address, 53)
    }
    return InetSocketAddress(address.substring(0, colon), address.substring(colon + 1).toInt())
}
