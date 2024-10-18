import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer
import java.util.Arrays
import kotlin.io.path.writeBytes

/**
 * Writes .git/index, the staging area, after a checkout. Without it, real git
 * thinks every file was deleted. Format: https://git-scm.com/docs/index-format (version 2).
 */
object GitIndex {
    data class Entry(val path: String, val mode: String, val hash: String, val size: Long)

    fun write(repository: Repository, entries: List<Entry>) {
        val sorted = entries
            .map { it to it.path.toByteArray() }
            .sortedWith(Comparator { a, b -> Arrays.compareUnsigned(a.second, b.second) })

        val out = ByteArrayOutputStream()
        out.write("DIRC".toByteArray(Charsets.US_ASCII))
        out.writeInt32(2)
        out.writeInt32(sorted.size)

        for ((entry, name) in sorted) {
            // ctime, mtime, device, inode, owner and group are left at zero. Git sees
            // the stat data doesn't match, checks the contents instead, and fills it in.
            val fixed = ByteBuffer.allocate(62)
            fixed.position(24)
            fixed.putInt(entry.mode.toInt(8))
            fixed.putInt(0).putInt(0) // uid, gid
            fixed.putInt(entry.size.toInt())
            fixed.put(entry.hash.hexToBytes())
            fixed.putShort(minOf(name.size, 0xFFF).toShort())
            out.write(fixed.array())
            out.write(name)
            // Each entry is NUL-padded to a multiple of 8 bytes, with at least one NUL.
            out.write(ByteArray(8 - (62 + name.size) % 8))
        }

        out.write(sha1(out.toByteArray())) // the file ends with a checksum of everything before it
        repository.gitDirectory.resolve("index").writeBytes(out.toByteArray())
    }

    private fun ByteArrayOutputStream.writeInt32(value: Int) {
        write(ByteBuffer.allocate(4).putInt(value).array())
    }
}
