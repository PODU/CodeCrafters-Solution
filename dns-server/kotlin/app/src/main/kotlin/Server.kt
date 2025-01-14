import java.io.IOException
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.SocketAddress
import java.util.concurrent.Callable
import java.util.concurrent.ExecutionException
import java.util.concurrent.Executors

/** Listens for DNS queries over UDP and answers each one on its own virtual thread. */
class Server(private val forwarder: Forwarder?) { // a null forwarder means answer everything ourselves

    fun serve(port: Int) {
        DatagramSocket(port).use { socket ->
            println("Listening on UDP port $port")
            while (true) {
                val buffer = ByteArray(4096)
                val packet = DatagramPacket(buffer, buffer.size)
                socket.receive(packet)
                val request = packet.data.copyOf(packet.length)
                val client = packet.socketAddress
                // Forwarding can take a while, so don't make other clients wait behind it.
                Thread.startVirtualThread { respond(socket, request, client) }
            }
        }
    }

    private fun respond(socket: DatagramSocket, request: ByteArray, client: SocketAddress) {
        try {
            val reply = answer(request)
            if (reply != null) {
                socket.send(DatagramPacket(reply, reply.size, client))
            }
        } catch (e: IOException) {
            System.err.println("Couldn't answer $client: ${e.message}")
        }
    }

    /** Null when the request is too broken to reply to. */
    fun answer(request: ByteArray): ByteArray? {
        val query = try {
            Message.parse(request, request.size)
        } catch (e: IllegalArgumentException) {
            // We can still say "format error", as long as there's an ID to reply to.
            if (request.size < 2) {
                return null
            }
            val id = ((request[0].toInt() and 0xFF) shl 8) or (request[1].toInt() and 0xFF)
            return reply(id, 0, false, FORMAT_ERROR, emptyList(), emptyList())
        }

        val header = query.header
        if (header.response) {
            return null // someone sent us a reply; answering it could start an endless back-and-forth
        }
        if (header.opcode != 0) {
            // Only standard queries (opcode 0) are supported.
            return reply(header.id, header.opcode, header.recursionDesired, NOT_IMPLEMENTED, query.questions, emptyList())
        }

        // Ask about every question at once, so that several questions take no
        // longer than one. The answers still go out in question order.
        val pending = Executors.newVirtualThreadPerTaskExecutor().use { executor ->
            query.questions.map { question ->
                executor.submit(Callable { answersFor(question, header.recursionDesired) })
            }
        }
        val answers = mutableListOf<Message.ResourceRecord>()
        for (future in pending) {
            try {
                answers += future.get()
            } catch (e: InterruptedException) {
                throw IOException("couldn't resolve a question", e)
            } catch (e: ExecutionException) {
                throw IOException("couldn't resolve a question", e)
            }
        }
        return reply(header.id, 0, header.recursionDesired, 0, query.questions, answers)
    }

    private fun answersFor(question: Message.Question, recursionDesired: Boolean): List<Message.ResourceRecord> {
        if (forwarder != null) {
            val upstream = forwarder.resolve(question, recursionDesired)
            if (!upstream.isNullOrEmpty()) {
                return upstream
            }
        }
        // Nobody to ask, or they didn't know: answer A questions with a fixed address.
        if (question.type == Message.TYPE_A && question.questionClass == Message.CLASS_IN) {
            return listOf(
                Message.ResourceRecord(question.name, Message.TYPE_A, Message.CLASS_IN, PLACEHOLDER_TTL, PLACEHOLDER_ADDRESS),
            )
        }
        return emptyList()
    }

    private companion object {
        /** Handed out when there's no upstream server, or it had nothing for us. */
        val PLACEHOLDER_ADDRESS = byteArrayOf(8, 8, 8, 8)
        const val PLACEHOLDER_TTL = 60L
        const val NOT_IMPLEMENTED = 4
        const val FORMAT_ERROR = 1

        fun reply(
            id: Int,
            opcode: Int,
            recursionDesired: Boolean,
            responseCode: Int,
            questions: List<Message.Question>,
            answers: List<Message.ResourceRecord>,
        ): ByteArray {
            val header = Message.Header(id, true, opcode, false, false, recursionDesired, false, responseCode)
            return Message(header, questions, answers, emptyList(), emptyList()).toBytes()
        }
    }
}
