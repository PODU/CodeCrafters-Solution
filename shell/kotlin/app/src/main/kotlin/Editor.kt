import java.io.File
import java.io.FileDescriptor
import java.io.FileInputStream
import java.io.IOException
import java.lang.ProcessBuilder.Redirect

/**
 * The JVM has no API for raw terminal input, so we ask stty. The usual settings go back
 * on while a command runs, otherwise it would get our raw terminal too.
 */
class Terminal {
    private val stty = listOf("/bin/stty", "/usr/bin/stty").firstOrNull { File(it).canExecute() } ?: "stty"
    private val originalSettings = runStty("-g")

    @Volatile
    private var raw = false

    init {
        if (isInteractive) Runtime.getRuntime().addShutdownHook(Thread { leaveRawMode() })
    }

    /** False when stdin is a pipe or a file, since stty refuses to read those settings. */
    val isInteractive: Boolean get() = originalSettings != null

    fun enterRawMode() {
        // -isig hands us Ctrl-C as a plain byte, so it can clear the line while editing.
        runStty("-icanon", "-echo", "-isig", "min", "1", "time", "0")
        raw = true
    }

    fun leaveRawMode() {
        val settings = originalSettings
        if (raw && settings != null) {
            runStty(settings)
            raw = false
        }
    }

    /** Output on success, null on failure. stty works on whatever its stdin is, so it inherits ours. */
    private fun runStty(vararg args: String): String? = try {
        val process = ProcessBuilder(listOf(stty) + args)
            .redirectInput(Redirect.INHERIT)
            .redirectError(Redirect.DISCARD)
            .start()
        val output = process.inputStream.readAllBytes().toString(Charsets.UTF_8).trim()
        if (process.waitFor() == 0) output else null
    } catch (e: IOException) {
        null
    } catch (e: InterruptedException) {
        Thread.currentThread().interrupt()
        null
    }
}

/** A small stand-in for readline: typing, cursor keys, history and TAB completion. */
class LineEditor(private val terminal: Terminal, private val history: History, private val completer: Completer) {
    private companion object {
        const val BELL = "\u0007"
        const val CLEAR_LINE = "\r\u001b[K"
        const val CTRL_A = 1
        const val CTRL_C = 3
        const val CTRL_D = 4
        const val CTRL_E = 5
        const val BACKSPACE = 8
        const val TAB = 9
        const val NEWLINE = 10
        const val RETURN = 13
        const val CTRL_U = 21
        const val ESCAPE = 27
        const val DELETE = 127

        fun moveLeft(columns: Int) = if (columns == 0) "" else "\u001b[${columns}D"
    }

    // Straight from the descriptor, one byte at a time. System.in buffers, and that
    // could swallow input meant for the program the user is about to run.
    private val input = FileInputStream(FileDescriptor.`in`)

    private val line = StringBuilder()
    private var prompt = ""
    private var cursor = 0

    /** Null at end of input. Works without a terminal too. */
    fun readLine(prompt: String): String? {
        val interactive = terminal.isInteractive
        // Go raw before showing the prompt, so nothing typed straight away gets echoed
        // by the terminal behind our back.
        if (interactive) terminal.enterRawMode()
        try {
            print(prompt)
            return edit(prompt)
        } finally {
            if (interactive) terminal.leaveRawMode()
        }
    }

    private fun edit(prompt: String): String? {
        this.prompt = prompt
        line.setLength(0)
        cursor = 0
        var position = history.size
        var unfinished = ""
        var previousWasTab = false

        while (true) {
            val key = input.read()
            when (key) {
                -1 -> return if (line.isEmpty()) null else line.toString()
                NEWLINE, RETURN -> {
                    print("\n")
                    return line.toString()
                }
                TAB -> complete(previousWasTab)
                BACKSPACE, DELETE -> deleteBeforeCursor()
                ESCAPE -> {
                    // A lone ESC press has nothing after it. Blocking here would eat the next key.
                    if (input.available() > 0 && input.read() == '['.code) {
                        when (input.read()) {
                            'A'.code -> if (position > 0) {
                                if (position == history.size) unfinished = line.toString()
                                position--
                                replaceLine(history[position])
                            }
                            'B'.code -> if (position < history.size) {
                                position++
                                replaceLine(if (position == history.size) unfinished else history[position])
                            }
                            'C'.code -> moveCursorTo(minOf(cursor + 1, line.length))
                            'D'.code -> moveCursorTo(maxOf(cursor - 1, 0))
                            'H'.code -> moveCursorTo(0)
                            'F'.code -> moveCursorTo(line.length)
                            '3'.code -> {
                                input.read() // the ~ that ends the Delete key's sequence
                                deleteAtCursor()
                            }
                        }
                    }
                }
                CTRL_A -> moveCursorTo(0)
                CTRL_E -> moveCursorTo(line.length)
                CTRL_U -> {
                    line.delete(0, cursor)
                    cursor = 0
                    redraw()
                }
                CTRL_C -> {
                    print("^C\n$prompt")
                    line.setLength(0)
                    cursor = 0
                    position = history.size
                    unfinished = ""
                }
                CTRL_D -> {
                    if (line.isEmpty()) {
                        print("\n")
                        return null
                    }
                    deleteAtCursor()
                }
                else -> if (key >= 0x20) insert(readCharacter(key))
            }
            previousWasTab = key == TAB
        }
    }

    /** Non-ASCII characters arrive as several bytes, and the first says how many follow. */
    private fun readCharacter(firstByte: Int): String {
        val extraBytes = when {
            firstByte >= 0xF0 -> 3
            firstByte >= 0xE0 -> 2
            firstByte >= 0xC0 -> 1
            else -> 0
        }
        val bytes = ByteArray(extraBytes + 1)
        bytes[0] = firstByte.toByte()
        for (i in 1..extraBytes) bytes[i] = input.read().toByte()
        return bytes.toString(Charsets.UTF_8)
    }

    private fun complete(secondTabInARow: Boolean) {
        val completion = completer.complete(line.toString(), cursor)
        val replacement = completion.replacement
        when {
            replacement != null -> {
                line.replace(completion.wordStart, cursor, replacement)
                cursor = completion.wordStart + replacement.length
                redraw()
            }
            secondTabInARow && completion.choices.isNotEmpty() -> {
                print("\n" + completion.choices.joinToString("  ") + "\n")
                redraw()
            }
            else -> print(BELL)
        }
    }

    private fun insert(text: String) {
        line.insert(cursor, text)
        cursor += text.length
        val rest = line.substring(cursor)
        print(text + rest + moveLeft(rest.length))
    }

    private fun deleteBeforeCursor() {
        if (cursor > 0) {
            line.deleteCharAt(--cursor)
            val rest = line.substring(cursor)
            print("\b$rest " + moveLeft(rest.length + 1))
        }
    }

    private fun deleteAtCursor() {
        if (cursor < line.length) {
            line.deleteCharAt(cursor)
            val rest = line.substring(cursor)
            print("$rest " + moveLeft(rest.length + 1))
        }
    }

    private fun moveCursorTo(position: Int) {
        if (position < cursor) {
            print(moveLeft(cursor - position))
        } else if (position > cursor) {
            print("\u001b[${position - cursor}C")
        }
        cursor = position
    }

    private fun replaceLine(text: String) {
        line.setLength(0)
        line.append(text)
        cursor = line.length
        redraw()
    }

    private fun redraw() = print(CLEAR_LINE + prompt + line + moveLeft(line.length - cursor))
}
