import java.io.IOException
import java.io.OutputStream

/** Thrown from inside a command. The message goes back to the client as an error reply. */
class CommandError(message: String) : RuntimeException(message, null, false, false) {
    companion object {
        fun wrongType() = CommandError("WRONGTYPE Operation against a key holding the wrong kind of value")
    }
}

/** Everything we track about one connection. out is null for internal work like replaying the AOF. */
class Client(private val out: OutputStream?, var authenticated: Boolean) {
    var username = "default"

    /** Commands waiting for EXEC. Null when we're not inside MULTI. */
    var queuedCommands: MutableList<List<String>>? = null

    /** Set when something sent during MULTI couldn't be queued, which dooms the EXEC. */
    var transactionRejected = false

    /** Key to the version it had when WATCH was called. */
    val watchedVersions = HashMap<String, Long>()

    val channels = LinkedHashSet<String>()

    /** For a replica connected to us: how far into our stream it says it has got. */
    @Volatile
    var acknowledgedOffset = 0L

    val inTransaction: Boolean get() = queuedCommands != null

    val isSubscribed: Boolean get() = channels.isNotEmpty()

    /** Synchronized because other connections write here too (PUBLISH, replication). */
    @Synchronized
    fun send(bytes: ByteArray) {
        val stream = out ?: return
        try {
            stream.write(bytes)
            stream.flush()
        } catch (e: IOException) {
            // The reading side will notice the broken connection and clean up.
        }
    }
}
