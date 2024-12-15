import java.io.IOException
import java.io.PrintStream
import java.nio.file.Files
import java.nio.file.Path
import java.nio.file.StandardOpenOption

class History {
    private val entries = mutableListOf<String>()

    // Entries before this index are already on disk, so `history -a` skips them.
    private var savedCount = 0

    val size: Int get() = entries.size

    operator fun get(index: Int): String = entries[index]

    fun add(line: String) {
        entries.add(line)
    }

    fun clear() {
        entries.clear()
        savedCount = 0
    }

    /** Prints the most recent entries, numbered from 1 over the whole history. */
    fun print(out: PrintStream, limit: Int) {
        val start = maxOf(0, entries.size - limit)
        for (i in start until entries.size) out.print("%5d  %s\n".format(i + 1, entries[i]))
    }

    fun readFrom(file: Path) {
        Files.readAllLines(file).filterTo(entries) { it.isNotBlank() }
    }

    fun writeTo(file: Path) {
        Files.writeString(file, entries.joinToString("") { "$it\n" })
        savedCount = entries.size
    }

    fun appendUnsavedTo(file: Path) {
        val unsaved = entries.subList(savedCount, entries.size).joinToString("") { "$it\n" }
        Files.writeString(file, unsaved, StandardOpenOption.CREATE, StandardOpenOption.APPEND)
        savedCount = entries.size
    }

    /** A missing or unreadable HISTFILE just means starting with no history. */
    fun loadAtStartup(file: Path) {
        try {
            readFrom(file)
        } catch (e: IOException) {
            // Normal on a first run. The file gets created on the way out.
        }
        savedCount = entries.size
    }

    fun appendUnsavedQuietly(file: Path) {
        try {
            appendUnsavedTo(file)
        } catch (e: IOException) {
            // Losing this session's history isn't worth a noisy exit.
        }
    }
}
