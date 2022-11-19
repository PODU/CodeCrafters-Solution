import java.io.BufferedOutputStream
import java.io.IOException
import java.io.OutputStream
import java.net.Socket
import java.util.Base64

/** The master's side of replication: handshakes, forwarding writes, and WAIT. */
class Replication(private val db: Database, config: Config) {
    private val isReplica = config.replicaOf != null
    private val replicas = ArrayList<Client>()

    /** How many bytes we've streamed to replicas since starting up. */
    private var offset = 0L

    fun register(handlers: MutableMap<String, Handler>) {
        handlers["REPLCONF"] = ::replconf
        handlers["PSYNC"] = ::psync
        handlers["WAIT"] = ::waitForReplicas
    }

    fun info(): String =
        "# Replication\r\n" +
            "role:" + (if (isReplica) "slave" else "master") + "\r\n" +
            "connected_slaves:" + replicas.size + "\r\n" +
            "master_replid:" + REPLICATION_ID + "\r\n" +
            "master_repl_offset:" + offset + "\r\n"

    private fun replconf(client: Client, args: List<String>): ByteArray? {
        if (args[1].equals("ACK", ignoreCase = true)) {
            // A replica answering our GETACK. WAIT might be waiting for exactly this.
            client.acknowledgedOffset = args[2].toLong()
            db.wakeWaiters()
            return null
        }
        return Resp.OK // listening-port and capa are only informational
    }

    /** We always do a full resync: say so, then send the whole (empty) snapshot. */
    private fun psync(client: Client, args: List<String>): ByteArray {
        replicas.add(client)
        return Resp.concat(
            Resp.simple("FULLRESYNC $REPLICATION_ID $offset"),
            Resp.bytes("$" + EMPTY_SNAPSHOT.size + "\r\n"),
            EMPTY_SNAPSHOT,
        )
    }

    fun propagate(command: List<String>) {
        if (replicas.isEmpty()) return
        val encoded = Resp.bulkArray(command)
        replicas.forEach { it.send(encoded) }
        offset += encoded.size
    }

    fun forget(client: Client) {
        replicas.remove(client)
    }

    /** WAIT numreplicas timeout: how many replicas have everything we've sent so far? */
    private fun waitForReplicas(client: Client, args: List<String>): ByteArray {
        val wanted = args[1].toInt()
        val timeoutMillis = args[2].toLong()

        // Nothing's been written yet, so every replica is trivially up to date.
        if (offset == 0L || replicas.isEmpty()) return Resp.integer(replicas.size)

        val target = offset
        replicas.forEach { it.send(GET_ACK) }
        offset += GET_ACK.size

        val deadline = if (timeoutMillis == 0L) Long.MAX_VALUE else System.currentTimeMillis() + timeoutMillis
        try {
            while (caughtUp(target) < wanted) {
                if (deadline != Long.MAX_VALUE && deadline - System.currentTimeMillis() <= 0) break
                db.awaitChange(deadline)
            }
        } catch (e: InterruptedException) {
            Thread.currentThread().interrupt()
        }
        return Resp.integer(caughtUp(target))
    }

    private fun caughtUp(target: Long): Int = replicas.count { it.acknowledgedOffset >= target }

    companion object {
        private const val REPLICATION_ID = "8371b4fb1155b71f4a04d3e1bc3e18c4a990aeeb"

        // A snapshot of an empty database, sent to every new replica. Taken from real Redis 7.2.
        private val EMPTY_SNAPSHOT: ByteArray = Base64.getDecoder().decode(
            "UkVESVMwMDEx+glyZWRpcy12ZXIFNy4yLjD6CnJlZGlzLWJpdHPAQPoFY3RpbWXCbQi8ZfoIdXNlZC1tZW3CsMQQAPoIYW9mLWJhc2XAAP/wbjv+wP9aog=="
        )

        private val GET_ACK = Resp.bulkArray(listOf("REPLCONF", "GETACK", "*"))

        fun isGetAck(command: List<String>): Boolean =
            command.size >= 2 &&
                command[0].equals("REPLCONF", ignoreCase = true) &&
                command[1].equals("GETACK", ignoreCase = true)
    }
}

/** The replica's side: connect to the master, do the handshake, then apply whatever it sends. */
class ReplicaLink(
    private val masterHost: String,
    private val masterPort: Int,
    private val ourPort: Int,
    private val commands: Commands,
) : Runnable {
    override fun run() {
        try {
            Socket(masterHost, masterPort).use { socket ->
                val out = BufferedOutputStream(socket.getOutputStream())
                val reader = RespReader(socket.getInputStream())

                // Each step waits for the master's answer before moving on.
                send(out, "PING")
                reader.readLine()
                send(out, "REPLCONF", "listening-port", ourPort.toString())
                reader.readLine()
                send(out, "REPLCONF", "capa", "psync2")
                reader.readLine()
                send(out, "PSYNC", "?", "-1")
                reader.readLine() // +FULLRESYNC <id> <offset>
                commands.loadSnapshot(reader.readSnapshot())

                followMaster(Client(out, true), reader)
            }
        } catch (e: IOException) {
            println("Lost the connection to the master: ${e.message}")
        }
    }

    /**
     * From here on the master streams its writes. We apply them without replying,
     * except to GETACK, which asks how many bytes we've processed so far.
     */
    private fun followMaster(master: Client, reader: RespReader) {
        var processed = 0L
        while (true) {
            val before = reader.bytesRead
            val command = reader.readCommand() ?: return
            if (Replication.isGetAck(command)) {
                // The answer leaves out this GETACK itself, which is still being processed.
                master.send(Resp.bulkArray(listOf("REPLCONF", "ACK", processed.toString())))
            } else if (command.isNotEmpty()) {
                commands.executeFromMaster(master, command)
            }
            processed += reader.bytesRead - before
        }
    }

    private fun send(out: OutputStream, vararg command: String) {
        out.write(Resp.bulkArray(command.toList()))
        out.flush()
    }
}
