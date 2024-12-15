import java.io.File
import java.io.IOException
import java.lang.ProcessBuilder.Redirect
import java.util.TreeMap

/**
 * replacement is the new text for line[wordStart, cursor), or null if there's nothing to
 * insert. Then choices holds what the user could pick from (empty when nothing matched).
 */
data class Completion(val wordStart: Int, val replacement: String?, val choices: List<String>)

/** Works out which word the cursor is on, reading quotes and escapes along the way. */
internal class WordUnderCursor(beforeCursor: String) {
    val earlierWords = mutableListOf<String>()
    var text = ""
    var start = 0
    var afterRedirection = false

    init {
        val current = StringBuilder()
        var quote: Char? = null
        var i = 0
        while (i < beforeCursor.length) {
            val c = beforeCursor[i]
            val hasNext = i + 1 < beforeCursor.length
            when {
                quote == '\'' -> if (c == '\'') quote = null else current.append(c)
                quote == '"' -> when {
                    c == '"' -> quote = null
                    c == '\\' && hasNext && beforeCursor[i + 1] in "\"\\\$`" -> current.append(beforeCursor[++i])
                    else -> current.append(c)
                }
                c == '\'' || c == '"' -> quote = c
                c == '\\' && hasNext -> current.append(beforeCursor[++i])
                c.isWhitespace() -> finishWord(current, i + 1)
                c == '|' || c == '&' -> {
                    finishWord(current, i + 1)
                    earlierWords.clear() // a new command starts after this
                    afterRedirection = false
                }
                c == '>' -> {
                    finishWord(current, i + 1)
                    afterRedirection = true
                }
                else -> current.append(c)
            }
            i++
        }
        text = current.toString()
    }

    private fun finishWord(current: StringBuilder, nextWordStart: Int) {
        if (current.isNotEmpty()) {
            if (!afterRedirection) earlierWords.add(current.toString())
            afterRedirection = false
            current.setLength(0)
        }
        start = nextWordStart
    }

    val inCommandPosition: Boolean get() = earlierWords.isEmpty() && !afterRedirection
    val command: String get() = earlierWords.firstOrNull() ?: ""
    val previous: String get() = earlierWords.lastOrNull() ?: ""
}

/** Decides what pressing TAB should do. Showing the result is the line editor's job. */
class Completer(private val shell: Shell) {
    private companion object {
        const val CHARS_TO_ESCAPE = " \t'\"\\\$&|<>;()*?#`!"
    }

    fun complete(line: String, cursor: Int): Completion {
        val word = WordUnderCursor(line.substring(0, cursor))
        if (word.inCommandPosition && '/' !in word.text) {
            val names = PathSearch.executablesStartingWith(word.text) + Builtins.NAMES.filter { it.startsWith(word.text) }
            return choose(word, "", names.associateWithTo(TreeMap<String, Boolean>()) { false }, escape = true)
        }
        val script = if (word.afterRedirection) null else shell.completionScripts[word.command]
        if (script != null && !word.inCommandPosition) {
            val candidates = runScript(script, word, line, cursor).filter { it.isNotBlank() }
            // Scripts answer with exact text, so it goes in as is, with no escaping.
            return choose(word, "", candidates.associateWithTo(TreeMap<String, Boolean>()) { false }, escape = false)
        }
        return completeFilename(word)
    }

    private fun completeFilename(word: WordUnderCursor): Completion {
        val slash = word.text.lastIndexOf('/')
        val directoryPart = word.text.substring(0, slash + 1)
        val prefix = word.text.substring(slash + 1)
        val home = shell.variable("HOME")
        val directory = if (directoryPart.startsWith("~/") && home != null) {
            File(home, directoryPart.substring(2))
        } else {
            shell.resolvePath(directoryPart).toFile()
        }
        val candidates = TreeMap<String, Boolean>()
        directory.listFiles { _, name -> name.startsWith(prefix) }?.forEach { candidates[it.name] = it.isDirectory }
        return choose(word, directoryPart, candidates, escape = true)
    }

    private fun runScript(script: String, word: WordUnderCursor, line: String, cursor: Int): List<String> {
        // bash's calling convention: the command, the word being completed and the word
        // before it. For `git <TAB>`, that word before it is `git` itself.
        val builder = ProcessBuilder(script, word.command, word.text, word.previous)
            .directory(shell.workingDirectory.toFile())
            .redirectInput(Redirect.from(NO_INPUT))
            .redirectError(Redirect.DISCARD)
        builder.environment()["COMP_LINE"] = line
        builder.environment()["COMP_POINT"] = line.substring(0, cursor).toByteArray(Charsets.UTF_8).size.toString()
        return try {
            val process = builder.start()
            val output = process.inputStream.readAllBytes().toString(Charsets.UTF_8)
            process.waitFor()
            output.lines()
        } catch (e: IOException) {
            emptyList() // a broken script is the same as having no suggestions
        }
    }

    /**
     * The shared rules: one match gets completed in full, several get completed as far as
     * they agree, and otherwise the user has a choice to make. candidates maps each name
     * to "is it a directory".
     */
    private fun choose(word: WordUnderCursor, directoryPart: String, candidates: TreeMap<String, Boolean>, escape: Boolean): Completion {
        if (candidates.isEmpty()) return Completion(word.start, null, emptyList())
        if (candidates.size == 1) {
            val name = candidates.firstKey()
            val ending = if (candidates.getValue(name)) "/" else " "
            return Completion(word.start, render(directoryPart + name, escape) + ending, emptyList())
        }
        val typed = word.text.substring(directoryPart.length)
        // In sorted order the first and last differ the most, so what they share,
        // everything in between shares too.
        val common = candidates.firstKey().commonPrefixWith(candidates.lastKey())
        if (common.length > typed.length && common.startsWith(typed)) {
            return Completion(word.start, render(directoryPart + common, escape), emptyList())
        }
        return Completion(word.start, null, candidates.map { (name, isDirectory) -> if (isDirectory) "$name/" else name })
    }

    private fun render(text: String, escape: Boolean): String =
        if (!escape) text else text.map { if (it in CHARS_TO_ESCAPE) "\\$it" else "$it" }.joinToString("")
}
