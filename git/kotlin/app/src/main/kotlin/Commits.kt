import java.time.ZonedDateTime
import kotlin.math.abs

/** Commit objects are plain text: headers, a blank line, then the message. */
object Commits {
    private const val AUTHOR = "CodeCrafters Kotlin <kotlin@codecrafters.io>"

    fun commit(repository: Repository, tree: String, parents: List<String>, message: String): String {
        val now = timestamp()
        val text = buildString {
            append("tree $tree\n")
            parents.forEach { append("parent $it\n") }
            append("author $AUTHOR $now\n")
            append("committer $AUTHOR $now\n")
            append('\n')
            append(message)
            if (message.isNotEmpty() && !message.endsWith('\n')) append('\n') // git always ends the message with a newline
        }
        return repository.write("commit", text.toByteArray())
    }

    /** The tree a commit points to, from its first line: "tree <hash>". */
    fun treeOf(repository: Repository, commitHash: String): String {
        val commit = repository.read(commitHash)
        if (commit.type != "commit") {
            throw GitException("$commitHash is a ${commit.type}, not a commit")
        }
        val firstLine = commit.content.decodeToString().substringBefore('\n')
        if (!firstLine.startsWith("tree ")) throw GitException("commit $commitHash has no tree")
        return firstLine.removePrefix("tree ").trim()
    }

    /** Seconds since the epoch and the local UTC offset, like "1700000000 +0530". */
    private fun timestamp(): String {
        val now = ZonedDateTime.now()
        val offsetMinutes = now.offset.totalSeconds / 60
        val sign = if (offsetMinutes < 0) '-' else '+'
        val minutes = abs(offsetMinutes)
        return "%d %c%02d%02d".format(now.toEpochSecond(), sign, minutes / 60, minutes % 60)
    }
}
