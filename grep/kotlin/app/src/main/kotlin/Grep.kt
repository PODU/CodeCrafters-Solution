import java.io.BufferedOutputStream
import java.io.FileDescriptor
import java.io.FileOutputStream
import java.io.IOException
import java.io.PrintStream
import java.nio.charset.StandardCharsets
import java.nio.file.Files
import java.nio.file.NoSuchFileException
import java.nio.file.Path
import kotlin.io.path.isDirectory
import kotlin.io.path.isRegularFile
import kotlin.io.path.name

enum class Color { ALWAYS, NEVER, AUTO }

data class Options(
    var onlyMatching: Boolean = false,
    var recursive: Boolean = false,
    var color: Color = Color.NEVER,
)

/** Runs a compiled pattern over stdin or files and prints what grep would. */
class Grep(private val regex: Pattern, private val options: Options) {
    private val highlight = when (options.color) {
        Color.ALWAYS -> true
        Color.NEVER -> false
        Color.AUTO -> stdoutIsTerminal()
    }
    private val out = PrintStream(
        BufferedOutputStream(FileOutputStream(FileDescriptor.out)), false, StandardCharsets.UTF_8,
    )
    private var anyLineMatched = false
    private var anyErrors = false

    /** Returns grep's exit code: 0 if something matched, 1 if nothing did, 2 if something went wrong. */
    fun run(files: List<String>): Int {
        if (files.isEmpty() && options.recursive) {
            searchTree(".", fromCurrentDirectory = true)
        } else if (files.isEmpty()) {
            try {
                search(String(System.`in`.readBytes(), StandardCharsets.UTF_8), null)
            } catch (e: IOException) {
                report("(standard input): ${e.message}")
            }
        } else {
            val showNames = files.size > 1
            for (file in files) {
                val path = Path.of(file)
                if (path.isDirectory()) {
                    if (options.recursive) searchTree(file, fromCurrentDirectory = false)
                    else report("$file: Is a directory")
                } else {
                    searchFile(path, file, showNames)
                }
            }
        }

        out.flush()
        return when {
            anyErrors -> 2
            anyLineMatched -> 0
            else -> 1
        }
    }

    /** With -r, every match gets its file's path in front, even if only one file turns up. */
    private fun searchTree(root: String, fromCurrentDirectory: Boolean) {
        // Searching "." shows paths like grep does: fruits.txt, not ./fruits.txt.
        // A trailing slash on the directory is dropped, so dir/ gives dir/fruits.txt.
        var name = root
        while (name.length > 1 && name.endsWith("/")) name = name.dropLast(1)
        walk(Path.of(root), if (fromCurrentDirectory) "" else "$name/", name)
    }

    /** Depth first, in name order, building names with "/" so they look the same everywhere. */
    private fun walk(directory: Path, prefix: String, display: String) {
        val entries = try {
            Files.list(directory).use { listing -> listing.sorted().toList() }
        } catch (e: IOException) {
            report("$display: ${e.message}")
            return
        }
        for (entry in entries) {
            val name = prefix + entry.name
            if (entry.isDirectory()) {
                walk(entry, "$name/", name)
            } else if (entry.isRegularFile()) {
                searchFile(entry, name, true)
            }
        }
    }

    private fun searchFile(path: Path, name: String, showName: Boolean) {
        try {
            search(String(Files.readAllBytes(path), StandardCharsets.UTF_8), if (showName) name else null)
        } catch (e: NoSuchFileException) {
            report("$name: No such file or directory")
        } catch (e: IOException) {
            report("$name: ${e.message}")
        }
    }

    private fun search(content: String, fileName: String?) {
        val prefix = if (fileName == null) "" else "$fileName:"
        for (line in splitLines(content)) {
            val text = line.codePoints().toArray()
            if (regex.find(text, 0) == null) continue
            anyLineMatched = true

            // grep ends lines with \n everywhere, so no println and its platform line separator.
            if (options.onlyMatching) {
                for (match in matchesIn(text)) {
                    out.print(prefix + paint(text, match.start, match.end) + '\n')
                }
            } else if (highlight) {
                out.print(prefix + highlightMatches(text) + '\n')
            } else {
                out.print(prefix + line + '\n')
            }
        }
    }

    /**
     * Every non-overlapping match in the line, left to right. Empty matches are
     * skipped over, since there's nothing in them to print or colour.
     */
    private fun matchesIn(text: IntArray): List<Pattern.Match> {
        val matches = mutableListOf<Pattern.Match>()
        var from = 0
        while (from <= text.size) {
            val match = regex.find(text, from) ?: break
            if (match.end == match.start) {
                from = match.start + 1
            } else {
                matches.add(match)
                from = match.end
            }
        }
        return matches
    }

    private fun highlightMatches(text: IntArray): String {
        val result = StringBuilder()
        var written = 0
        for (match in matchesIn(text)) {
            result.append(String(text, written, match.start - written))
            result.append(paint(text, match.start, match.end))
            written = match.end
        }
        result.append(String(text, written, text.size - written))
        return result.toString()
    }

    private fun paint(text: IntArray, start: Int, end: Int): String {
        val piece = String(text, start, end - start)
        return if (highlight) "$HIGHLIGHT_START$piece$HIGHLIGHT_END" else piece
    }

    private fun report(message: String) {
        out.flush()
        System.err.println("grep: $message")
        anyErrors = true
    }

    companion object {
        private const val HIGHLIGHT_START = "\u001b[01;31m"
        private const val HIGHLIGHT_END = "\u001b[m"

        /** Lines split on \n. A newline at the very end finishes the last line rather than starting a new one. */
        private fun splitLines(content: String): List<String> {
            // Completely empty input still counts as one empty line, so a pattern like \d? can match it.
            if (content.isEmpty()) return listOf("")
            return content.removeSuffix("\n").split('\n')
        }

        /**
         * For --color=auto. The JVM can't ask isatty() about stdout directly, and
         * System.console() also cares about stdin, which is usually a pipe for grep.
         * On Linux, /proc says where stdout really goes.
         */
        private fun stdoutIsTerminal(): Boolean = try {
            val target = Files.readSymbolicLink(Path.of("/proc/self/fd/1")).toString()
            target.startsWith("/dev/pts/") || target.startsWith("/dev/tty")
        } catch (e: IOException) {
            System.console() != null
        } catch (e: UnsupportedOperationException) {
            System.console() != null
        }
    }
}
