import java.io.ByteArrayOutputStream
import java.io.IOException
import java.nio.file.Files
import java.nio.file.Path
import java.nio.file.StandardCopyOption
import java.security.MessageDigest
import java.util.HexFormat
import java.util.zip.DeflaterOutputStream
import java.util.zip.InflaterInputStream
import kotlin.io.path.createDirectories
import kotlin.io.path.exists
import kotlin.io.path.readBytes
import kotlin.io.path.writeBytes
import kotlin.io.path.writeText

/** Anything git itself would call fatal. main() prints it and exits with 128. */
class GitException(message: String, cause: Throwable? = null) : IOException(message, cause)

/** An object's type ("blob", "tree", "commit" or "tag") and its content, without the header. */
class GitObject(val type: String, val content: ByteArray)

fun ByteArray.toHex(): String = HexFormat.of().formatHex(this)

fun String.hexToBytes(): ByteArray = HexFormat.of().parseHex(this)

fun sha1(data: ByteArray): ByteArray = MessageDigest.getInstance("SHA-1").digest(data)

fun ByteArray.indexOfByte(target: Byte, from: Int): Int {
    for (i in from until size) {
        if (this[i] == target) return i
    }
    return -1
}

/**
 * The .git directory, and the object database inside it. Every object is stored
 * as its own zlib-compressed file, named after the SHA-1 of "<type> <size>\0<content>".
 */
class Repository(workTree: Path) {
    val workTree: Path = workTree.toAbsolutePath()
    val gitDirectory: Path = this.workTree.resolve(".git")

    fun init(branch: String) {
        gitDirectory.resolve("objects").createDirectories()
        gitDirectory.resolve("refs").resolve("heads").createDirectories()
        gitDirectory.resolve("refs").resolve("tags").createDirectories()
        gitDirectory.resolve("HEAD").writeText("ref: refs/heads/$branch\n")
    }

    /** Stores an object, if it isn't already there, and returns its hash in hex. */
    fun write(type: String, content: ByteArray): String {
        val stored = withHeader(type, content)
        val hash = sha1(stored).toHex()
        val file = objectPath(hash)
        if (!file.exists()) {
            file.parent.createDirectories()
            // Write somewhere else first and move it into place, so a crash can't leave half an object behind.
            val tmp = Files.createTempFile(file.parent, "tmp_obj_", "")
            tmp.writeBytes(deflate(stored))
            Files.move(tmp, file, StandardCopyOption.REPLACE_EXISTING)
        }
        return hash
    }

    fun read(hash: String): GitObject = readOrNull(hash) ?: throw GitException("Not a valid object name $hash")

    /** Like [read], but null when the object isn't in the repository. */
    fun readOrNull(hash: String): GitObject? {
        if (hash.length < 4) return null
        val file = objectPath(hash)
        if (!file.exists()) return null
        val stored = inflate(file.readBytes())
        val space = stored.indexOfByte(' '.code.toByte(), 0)
        val nul = if (space < 0) -1 else stored.indexOfByte(0, space)
        if (nul < 0) throw GitException("object $hash is corrupt")
        return GitObject(stored.decodeToString(0, space), stored.copyOfRange(nul + 1, stored.size))
    }

    fun writeRef(name: String, hash: String) {
        val ref = gitDirectory.resolve(name)
        ref.parent.createDirectories()
        ref.writeText("$hash\n")
    }

    // The first two hex digits become a directory, so no one directory ends up with millions of files.
    private fun objectPath(hash: String): Path =
        gitDirectory.resolve("objects").resolve(hash.substring(0, 2)).resolve(hash.substring(2))

    companion object {
        /** The hash an object would get, without storing it. */
        fun hash(type: String, content: ByteArray): String = sha1(withHeader(type, content)).toHex()

        private fun withHeader(type: String, content: ByteArray): ByteArray =
            "$type ${content.size}\u0000".toByteArray(Charsets.US_ASCII) + content

        private fun deflate(data: ByteArray): ByteArray {
            val out = ByteArrayOutputStream()
            DeflaterOutputStream(out).use { it.write(data) }
            return out.toByteArray()
        }

        private fun inflate(data: ByteArray): ByteArray =
            try {
                InflaterInputStream(data.inputStream()).use { it.readBytes() }
            } catch (e: IOException) {
                throw GitException("object file is corrupt", e)
            }
    }
}
