import java.io.ByteArrayOutputStream
import java.io.OutputStream
import java.util.zip.GZIPOutputStream

/** An HTTP response, built up and then written out in one go. */
class Response(val status: Int) {
    private val headers = LinkedHashMap<String, String>()
    private var content = ByteArray(0)

    fun header(name: String, value: String): Response = apply { headers[name] = value }

    fun body(contentType: String, bytes: ByteArray): Response = apply {
        headers["Content-Type"] = contentType
        content = bytes
    }

    /** Compresses the body with gzip. Content-Length, added when writing, then gives the compressed size. */
    fun gzip(): Response = apply {
        val compressed = ByteArrayOutputStream()
        GZIPOutputStream(compressed).use { it.write(content) }
        content = compressed.toByteArray()
        headers["Content-Encoding"] = "gzip"
    }

    val hasBody: Boolean
        get() = content.isNotEmpty()

    /** A response to HEAD gets the same headers as GET would, but no body. */
    fun writeTo(out: OutputStream, includeBody: Boolean) {
        val head = buildString {
            append("HTTP/1.1 ").append(status).append(' ').append(REASONS[status] ?: "Unknown").append("\r\n")
            for ((name, value) in headers) {
                append(name).append(": ").append(value).append("\r\n")
            }
            // Content-Length is always sent, even when it's 0. Without it, a client on a
            // kept-alive connection can't tell where this response ends and the next begins.
            append("Content-Length: ").append(content.size).append("\r\n")
            append("\r\n")
        }
        out.write(head.toByteArray(Charsets.ISO_8859_1))
        if (includeBody) {
            out.write(content)
        }
        out.flush()
    }

    companion object {
        private val REASONS = mapOf(
            200 to "OK",
            201 to "Created",
            400 to "Bad Request",
            403 to "Forbidden",
            404 to "Not Found",
            405 to "Method Not Allowed",
            413 to "Content Too Large",
            431 to "Request Header Fields Too Large",
            500 to "Internal Server Error",
            501 to "Not Implemented",
            505 to "HTTP Version Not Supported",
        )

        /**
         * text comes from the request, which is read as ISO-8859-1 (one char per byte), so
         * encoding it the same way sends back exactly the bytes the client sent.
         */
        fun text(text: String): Response = Response(200).body("text/plain", text.toByteArray(Charsets.ISO_8859_1))
    }
}
