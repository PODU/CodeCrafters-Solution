import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.InetSocketAddress
import java.net.SocketTimeoutException
import java.util.concurrent.ThreadLocalRandom

/**
 * Passes questions on to another DNS server. That server only answers
 * messages with a single question in them, so each question goes on its own.
 */
class Forwarder(private val upstream: InetSocketAddress) {

    /** Upstream's answers to one question, or null if it never replied. */
    fun resolve(question: Message.Question, recursionDesired: Boolean): List<Message.ResourceRecord>? {
        // A fresh ID for each query, so a late reply to some earlier query can't be mistaken for this one.
        val id = ThreadLocalRandom.current().nextInt(0x10000)
        val query = Message(
            Message.Header(id, false, 0, false, false, recursionDesired, false, 0),
            listOf(question), emptyList(), emptyList(), emptyList(),
        )
        val bytes = query.toBytes()

        // Each query gets its own socket, so replies can't get mixed up between threads.
        DatagramSocket().use { socket ->
            socket.send(DatagramPacket(bytes, bytes.size, upstream))
            val buffer = ByteArray(4096)
            val deadline = System.currentTimeMillis() + TIMEOUT_MILLIS
            while (System.currentTimeMillis() < deadline) {
                // Stray packets don't get to stretch the wait past the deadline.
                socket.soTimeout = (deadline - System.currentTimeMillis()).coerceAtLeast(1).toInt()
                val packet = DatagramPacket(buffer, buffer.size)
                try {
                    socket.receive(packet)
                } catch (e: SocketTimeoutException) {
                    return null
                }
                val reply = try {
                    Message.parse(packet.data, packet.length)
                } catch (garbled: IllegalArgumentException) {
                    continue
                }
                if (reply.header.response && reply.header.id == id) {
                    return reply.answers
                }
            }
            return null
        }
    }

    private companion object {
        // Clients usually give up after about two seconds, so leave time to answer them anyway.
        const val TIMEOUT_MILLIS = 1000
    }
}
