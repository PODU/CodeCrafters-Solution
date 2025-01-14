import java.io.ByteArrayOutputStream

/**
 * A DNS message: a 12-byte header, then the question, answer, authority and
 * additional sections. The wire format is in RFC 1035, section 4.1.
 */
data class Message(
    val header: Header,
    val questions: List<Question>,
    val answers: List<ResourceRecord>,
    val authorities: List<ResourceRecord>,
    val additionals: List<ResourceRecord>,
) {
    /** Only the flags. The section counts come from the lists when the message is written. */
    data class Header(
        val id: Int,
        val response: Boolean,
        val opcode: Int,
        val authoritative: Boolean,
        val truncated: Boolean,
        val recursionDesired: Boolean,
        val recursionAvailable: Boolean,
        val responseCode: Int,
    )

    data class Question(val name: String, val type: Int, val questionClass: Int)

    /**
     * A resource record. data is kept as raw bytes: for an A record, the four bytes of the address.
     * Not a data class, since nothing compares records and arrays only compare by identity anyway.
     */
    class ResourceRecord(val name: String, val type: Int, val recordClass: Int, val ttl: Long, val data: ByteArray)

    /** Writes the message out without compressing names. The tester doesn't need it, and the answers stay small. */
    fun toBytes(): ByteArray {
        val out = ByteArrayOutputStream(512)
        out.u16(header.id)
        val flags = (if (header.response) 0x8000 else 0) or
            ((header.opcode and 0xF) shl 11) or
            (if (header.authoritative) 0x0400 else 0) or
            (if (header.truncated) 0x0200 else 0) or
            (if (header.recursionDesired) 0x0100 else 0) or
            (if (header.recursionAvailable) 0x0080 else 0) or
            (header.responseCode and 0xF)
        out.u16(flags)
        out.u16(questions.size)
        out.u16(answers.size)
        out.u16(authorities.size)
        out.u16(additionals.size)

        for (question in questions) {
            out.name(question.name)
            out.u16(question.type)
            out.u16(question.questionClass)
        }
        for (section in listOf(answers, authorities, additionals)) {
            for (record in section) {
                out.name(record.name)
                out.u16(record.type)
                out.u16(record.recordClass)
                out.u16((record.ttl ushr 16).toInt())
                out.u16(record.ttl.toInt())
                out.u16(record.data.size)
                out.writeBytes(record.data)
            }
        }
        return out.toByteArray()
    }

    companion object {
        const val TYPE_A = 1
        const val CLASS_IN = 1

        fun parse(packet: ByteArray, length: Int): Message {
            val input = Reader(packet, length)
            val id = input.u16()
            val flags = input.u16()
            val header = Header(
                id = id,
                response = (flags and 0x8000) != 0,
                opcode = (flags shr 11) and 0xF,
                authoritative = (flags and 0x0400) != 0,
                truncated = (flags and 0x0200) != 0,
                recursionDesired = (flags and 0x0100) != 0,
                recursionAvailable = (flags and 0x0080) != 0,
                responseCode = flags and 0xF,
            )
            val questionCount = input.u16()
            val answerCount = input.u16()
            val authorityCount = input.u16()
            val additionalCount = input.u16()

            val questions = List(questionCount) { Question(input.name(), input.u16(), input.u16()) }
            return Message(
                header, questions,
                input.records(answerCount), input.records(authorityCount), input.records(additionalCount),
            )
        }

        private fun ByteArrayOutputStream.u16(value: Int) {
            write(value shr 8)
            write(value)
        }

        private fun ByteArrayOutputStream.name(name: String) {
            if (name.isNotEmpty()) {
                // Like Java's String.split, trailing empty labels are dropped, so "example.com." still writes.
                for (label in name.split('.').dropLastWhile { it.isEmpty() }) {
                    val bytes = label.toByteArray(Charsets.ISO_8859_1)
                    require(bytes.isNotEmpty() && bytes.size <= 63) { "bad label in $name" }
                    write(bytes.size)
                    writeBytes(bytes)
                }
            }
            write(0) // the root: an empty label ends every name
        }
    }
}

/** Reads a message front to back. Only the first length bytes of packet count. */
private class Reader(private val packet: ByteArray, private val length: Int) {
    private var position = 0

    fun u8(): Int {
        require(position < length) { "message ends early" }
        return packet[position++].toInt() and 0xFF
    }

    fun u16(): Int = (u8() shl 8) or u8()

    fun u32(): Long = (u16().toLong() shl 16) or u16().toLong()

    fun records(count: Int): List<Message.ResourceRecord> = List(count) {
        val name = name()
        val type = u16()
        val recordClass = u16()
        val ttl = u32()
        val dataLength = u16()
        require(position + dataLength <= length) { "record data runs past the end of the message" }
        val data = packet.copyOfRange(position, position + dataLength)
        position += dataLength
        Message.ResourceRecord(name, type, recordClass, ttl, data)
    }

    /**
     * A name is a run of labels, each a length byte and that many characters,
     * ending with a zero length. To save space, a name can instead end with a
     * pointer: two bytes starting with binary 11, whose other 14 bits give
     * the offset of the rest of the name earlier in the message.
     */
    fun name(): String {
        val name = StringBuilder()
        var cursor = position
        var jumped = false
        var jumps = 0
        while (true) {
            require(cursor < length) { "name runs past the end of the message" }
            val labelLength = packet[cursor].toInt() and 0xFF
            if ((labelLength and 0xC0) == 0xC0) {
                require(cursor + 1 < length) { "name runs past the end of the message" }
                require(++jumps <= 64) { "compression pointers go round in a loop" }
                val target = ((labelLength and 0x3F) shl 8) or (packet[cursor + 1].toInt() and 0xFF)
                if (!jumped) {
                    position = cursor + 2 // reading carries on after the pointer, not after where it points
                    jumped = true
                }
                cursor = target
                continue
            }
            if (labelLength == 0) {
                if (!jumped) {
                    position = cursor + 1
                }
                return name.toString()
            }
            require(cursor + 1 + labelLength <= length) { "label runs past the end of the message" }
            if (name.isNotEmpty()) {
                name.append('.')
            }
            name.append(String(packet, cursor + 1, labelLength, Charsets.ISO_8859_1))
            cursor += 1 + labelLength
        }
    }
}
