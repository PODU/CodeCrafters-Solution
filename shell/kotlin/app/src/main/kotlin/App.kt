import java.io.FileDescriptor
import java.io.FileOutputStream
import java.io.IOException
import java.io.PrintStream
import java.nio.file.Path
import java.util.TreeMap
import kotlin.system.exitProcess

/** The read-eval-print loop, plus the state that builtins are allowed to change. */
class Shell {
    private companion object {
        const val PROMPT = "$ "
    }

    val history = History()
    val jobs = JobTable()
    val variables = TreeMap<String, String?>() // a null value means declared without one
    val completionScripts = HashMap<String, String>()

    // A JVM can't chdir, so the working directory is just a value we keep and hand to
    // every child process and every relative path we open.
    var workingDirectory: Path = Path.of("").toAbsolutePath()

    private val builtins = Builtins(this)
    private val runner = CommandRunner(this, builtins)
    private val editor = LineEditor(Terminal(), history, Completer(this))

    fun run(): Int {
        val historyFile = System.getenv("HISTFILE")
        if (historyFile != null) history.loadAtStartup(resolvePath(historyFile))

        var exitStatus = 0
        try {
            while (true) {
                jobs.reportFinishedJobs(System.out)
                val line = editor.readLine(PROMPT) ?: break
                if (line.isBlank()) continue
                history.add(line)
                execute(line)
            }
        } catch (exit: ExitRequest) {
            exitStatus = exit.status
        } catch (e: IOException) {
            System.err.print("shell: lost the terminal: ${e.message}\n")
            exitStatus = 1
        }

        if (historyFile != null) history.appendUnsavedQuietly(resolvePath(historyFile))
        return exitStatus
    }

    private fun execute(line: String) {
        val parsed = try {
            Parser.parse(line, this::variable)
        } catch (e: ShellSyntaxError) {
            System.err.print("${e.message}\n")
            return
        }
        if (parsed.commands.isEmpty()) return

        val pipeline = runner.start(parsed.commands, parsed.background)
        if (parsed.background) {
            val number = jobs.add(pipeline, line.trim().removeSuffix("&").trim())
            print("[$number] ${pipeline.pid()}\n")
            pipeline.releaseOutput()
        } else {
            pipeline.waitUntilFinished()
        }
    }

    /** Shell variables win, then the environment. Null if it's set in neither. */
    fun variable(name: String): String? = variables[name] ?: System.getenv(name)

    fun resolvePath(path: String): Path = workingDirectory.resolve(path)
}

fun main() {
    // The default System.out buffers, which is no good for a prompt with no newline
    // after it. Going straight to the file descriptor fixes that.
    System.setOut(PrintStream(FileOutputStream(FileDescriptor.out), true, Charsets.UTF_8))
    System.setErr(PrintStream(FileOutputStream(FileDescriptor.err), true, Charsets.UTF_8))

    // Ctrl-C goes to everything in the foreground process group, us included. It should
    // kill the running command and leave the shell alone.
    sun.misc.Signal.handle(sun.misc.Signal("INT")) { }

    exitProcess(Shell().run())
}
