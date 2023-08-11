import java.io.ByteArrayOutputStream
import java.io.InputStream

/** One parsed HTTP/1.x request. Header names are stored in lower case, since they're case-insensitive. */
class Request(
    val method: String,
    val target: String,
    val version: String,
    private val headers: Map<String, String>,
    val body: ByteArray,
) {
    /** The request was malformed. [status] is the error to answer with, usually 400. */
    class BadRequest(val status: Int, message: String) : Exception(message)

    fun header(name: String): String? = headers[name.lowercase()]

    /** The path part of the target, without any "?query". */
    val path: String
        get() = target.substringBefore('?')

    /**
     * Should the connection stay open after this request? HTTP/1.1 keeps it
     * open unless told "close", and HTTP/1.0 closes it unless told "keep-alive".
     */
    val keepAlive: Boolean
        get() {
            val tokens = header("Connection")?.lowercase() ?: ""
            return if (version == "HTTP/1.0") "keep-alive" in tokens else "close" !in tokens
        }

    companion object {
        private const val MAX_LINE = 8 * 1024
        private const val MAX_HEADERS = 100
        const val MAX_BODY = 16 * 1024 * 1024

        /** Null if the client closed the connection cleanly between requests. */
        fun read(input: InputStream): Request? {
            var requestLine = readLine(input)
            // Some clients send stray blank lines between requests, and RFC 9112 says to skip them.
            while (requestLine != null && requestLine.isEmpty()) {
                requestLine = readLine(input)
            }
            if (requestLine == null) {
                return null
            }

            // Like Java's String.split, trailing empty fields are dropped, so "GET / HTTP/1.1 " still parses.
            val parts = requestLine.split(" ").dropLastWhile { it.isEmpty() }
            if (parts.size != 3 || parts[0].isEmpty() || parts[1].isEmpty()) {
                throw BadRequest(400, "bad request line: $requestLine")
            }
            val version = parts[2]
            if (version != "HTTP/1.1" && version != "HTTP/1.0") {
                throw BadRequest(505, "unsupported version $version")
            }

            val headers = LinkedHashMap<String, String>()
            while (true) {
                val line = readLine(input)
                    ?: throw BadRequest(400, "connection closed in the middle of the headers")
                if (line.isEmpty()) {
                    break // a blank line ends the headers
                }
                if (headers.size >= MAX_HEADERS) {
                    throw BadRequest(431, "too many headers")
                }
                val colon = line.indexOf(':')
                if (colon <= 0) {
                    throw BadRequest(400, "bad header line: $line")
                }
                val name = line.substring(0, colon).stripWhitespace().lowercase()
                val value = line.substring(colon + 1).stripWhitespace()
                // A repeated header is the same as one header with the values joined by commas.
                headers[name] = headers[name]?.let { "$it, $value" } ?: value
            }

            return Request(parts[0], parts[1], version, headers, readBody(input, headers))
        }

        private fun readBody(input: InputStream, headers: Map<String, String>): ByteArray {
            val transferEncoding = headers["transfer-encoding"]
            if (transferEncoding != null) {
                if (!transferEncoding.equals("chunked", ignoreCase = true)) {
                    throw BadRequest(501, "unsupported transfer encoding $transferEncoding")
                }
                return readChunked(input)
            }

            val contentLength = headers["content-length"] ?: return ByteArray(0)
            val length = contentLength.toLongOrNull()
            if (length == null || length < 0) {
                throw BadRequest(400, "bad Content-Length: $contentLength")
            }
            if (length > MAX_BODY) {
                throw BadRequest(413, "body too big")
            }
            val body = input.readNBytes(length.toInt())
            if (body.size < length) {
                throw BadRequest(400, "connection closed before the whole body arrived")
            }
            return body
        }

        /** Chunked bodies are a series of "<size in hex>\r\n<data>\r\n", ending with a chunk of size 0. */
        private fun readChunked(input: InputStream): ByteArray {
            val body = ByteArrayOutputStream()
            while (true) {
                val sizeLine = readLine(input)
                    ?: throw BadRequest(400, "connection closed in the middle of a chunked body")
                // Chunk extensions can follow the size after a ';'; they're ignored.
                val hex = sizeLine.substringBefore(';').stripWhitespace()
                val size = hex.toIntOrNull(16) ?: throw BadRequest(400, "bad chunk size: $sizeLine")
                if (size < 0 || body.size() + size.toLong() > MAX_BODY) {
                    throw BadRequest(413, "body too big")
                }
                if (size == 0) {
                    // Optional trailer headers follow the last chunk, up to a blank line.
                    do {
                        val trailer = readLine(input)
                    } while (trailer != null && trailer.isNotEmpty())
                    return body.toByteArray()
                }
                val chunk = input.readNBytes(size)
                if (chunk.size < size) {
                    throw BadRequest(400, "connection closed in the middle of a chunk")
                }
                body.write(chunk)
                readLine(input) // the CRLF after each chunk's data
            }
        }

        /**
         * Reads one line, without its line ending. Lines should end in CRLF, but a bare
         * LF is accepted too. Returns null at the end of the stream if nothing was read.
         */
        private fun readLine(input: InputStream): String? {
            val line = ByteArrayOutputStream()
            while (true) {
                val b = input.read()
                if (b < 0) {
                    if (line.size() == 0) {
                        return null
                    }
                    throw BadRequest(400, "connection closed in the middle of a line")
                }
                if (b == '\n'.code) {
                    break
                }
                line.write(b)
                if (line.size() > MAX_LINE) {
                    throw BadRequest(431, "line too long")
                }
            }
            val bytes = line.toByteArray()
            val length = if (bytes.isNotEmpty() && bytes.last() == '\r'.code.toByte()) bytes.size - 1 else bytes.size
            return String(bytes, 0, length, Charsets.ISO_8859_1)
        }
    }
}

/**
 * Trims whitespace the way Java's String.strip does. Kotlin's trim() also strips
 * the non-breaking space (byte 0xA0 in ISO-8859-1), which would change header values.
 */
internal fun String.stripWhitespace(): String = trim { Character.isWhitespace(it) }
