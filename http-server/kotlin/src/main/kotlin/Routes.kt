import java.nio.file.Files
import java.nio.file.InvalidPathException
import java.nio.file.NoSuchFileException
import java.nio.file.Path

/**
 * The endpoints:
 *   GET  /                  200, empty
 *   GET  /echo/{text}       the text back, as text/plain
 *   GET  /user-agent        the User-Agent header back
 *   GET  /files/{name}      a file from the --directory
 *   POST /files/{name}      saves the body as a file in the --directory
 * HEAD works wherever GET does.
 *
 * File I/O errors propagate as IOException; the server turns them into a 500.
 */
class Routes(directory: Path?) {
    private val directory: Path? = directory?.toAbsolutePath()?.normalize() // null when --directory wasn't given

    fun handle(request: Request): Response {
        val path = request.path
        val method = if (request.method == "HEAD") "GET" else request.method

        return when {
            path == "/" -> if (method == "GET") Response(200) else notAllowed("GET, HEAD")
            path.startsWith("/echo/") ->
                if (method == "GET") Response.text(path.removePrefix("/echo/")) else notAllowed("GET, HEAD")
            path == "/user-agent" ->
                if (method == "GET") Response.text(request.header("User-Agent") ?: "") else notAllowed("GET, HEAD")
            path.startsWith("/files/") && directory != null -> when (method) {
                "GET" -> readFile(path.removePrefix("/files/"))
                "POST" -> writeFile(path.removePrefix("/files/"), request.body)
                else -> notAllowed("GET, HEAD, POST")
            }
            else -> Response(404)
        }
    }

    private fun readFile(name: String): Response {
        val file = resolve(name)
        if (file == null || !Files.isRegularFile(file)) {
            return Response(404)
        }
        return try {
            Response(200).body("application/octet-stream", Files.readAllBytes(file))
        } catch (deletedJustNow: NoSuchFileException) {
            Response(404)
        }
    }

    private fun writeFile(name: String, content: ByteArray): Response {
        val file = resolve(name)
        if (file == null || Files.isDirectory(file)) {
            return Response(403)
        }
        Files.createDirectories(file.parent)
        Files.write(file, content)
        return Response(201)
    }

    /**
     * Maps a name from the URL to a file in the directory. Returns null for
     * names that would escape it, like "../../etc/passwd".
     */
    private fun resolve(name: String): Path? {
        val dir = directory ?: return null
        val decoded = percentDecode(name)
        if (decoded.isNullOrEmpty() || '\u0000' in decoded) {
            return null
        }
        val file = try {
            dir.resolve(decoded).normalize()
        } catch (e: InvalidPathException) {
            return null
        }
        return if (file.startsWith(dir) && file != dir) file else null
    }

    companion object {
        /**
         * Turns %2F and friends back into characters. Returns null if an escape is broken.
         * Names without escapes go through the UTF-8 decode too, or a raw "é" would become "Ã©".
         */
        private fun percentDecode(text: String): String? {
            val out = ByteArray(text.length)
            var length = 0
            var i = 0
            while (i < text.length) {
                val c = text[i]
                if (c == '%') {
                    if (i + 2 >= text.length) {
                        return null
                    }
                    val high = Character.digit(text[i + 1], 16)
                    val low = Character.digit(text[i + 2], 16)
                    if (high < 0 || low < 0) {
                        return null
                    }
                    out[length++] = (high shl 4 or low).toByte()
                    i += 3
                } else {
                    out[length++] = c.code.toByte()
                    i++
                }
            }
            return String(out, 0, length, Charsets.UTF_8)
        }

        private fun notAllowed(allowed: String): Response = Response(405).header("Allow", allowed)

        /**
         * Picks gzip if the client's Accept-Encoding lists it, like "deflate, gzip;q=0.8".
         * A q of 0 means "not this one".
         */
        fun acceptsGzip(request: Request): Boolean {
            val accepted = request.header("Accept-Encoding") ?: return false
            for (entry in accepted.split(",")) {
                val parts = entry.split(";")
                if (parts[0].stripWhitespace().lowercase() != "gzip") {
                    continue
                }
                for (parameter in parts.drop(1).map { it.stripWhitespace().lowercase() }) {
                    if (parameter.startsWith("q=")) {
                        val q = parameter.substring(2).toDoubleOrNull() ?: return false
                        return q > 0
                    }
                }
                return true
            }
            return false
        }
    }
}
