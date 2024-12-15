import java.io.Closeable
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.io.PrintStream
import java.lang.ProcessBuilder.Redirect
import java.nio.file.Files
import java.util.concurrent.TimeUnit
import kotlin.concurrent.thread

val NO_INPUT = File(if (File.separatorChar == '\\') "NUL" else "/dev/null")

/** Everything started for one line. Its fate is decided by the last command. */
class RunningPipeline(
    private val processes: List<Process>,
    private val lastProcess: Process?,
    private val lastWorker: Thread?, // at most one of these two is set; neither means it ran inline
    private val heldOutput: InputStream? = null, // a background job's stdout, see releaseOutput
) {
    private companion object {
        const val STRAGGLER_GRACE_MILLIS = 200L
    }

    val isFinished: Boolean
        get() = lastProcess?.let { !it.isAlive } ?: (lastWorker == null || !lastWorker.isAlive)

    fun waitUntilFinished() {
        try {
            if (lastProcess != null) lastProcess.waitFor() else lastWorker?.join()
            // `tail -f file | head -n 5` would hang if we waited for tail, which only
            // notices head is gone on its next write. The rest get a moment, then stop.
            val deadline = System.currentTimeMillis() + STRAGGLER_GRACE_MILLIS
            for (process in processes) {
                process.waitFor(maxOf(0, deadline - System.currentTimeMillis()), TimeUnit.MILLISECONDS)
            }
        } catch (e: InterruptedException) {
            Thread.currentThread().interrupt()
        }
        stopStragglers()
    }

    fun stopStragglers() = processes.forEach { it.destroy() }

    /** Lets a background job's output through, once its "[n] pid" line is out. */
    fun releaseOutput() {
        val held = heldOutput ?: return
        thread(isDaemon = true) {
            try {
                held.use { input ->
                    val buffer = ByteArray(8192)
                    while (true) {
                        val length = input.read(buffer)
                        if (length < 0) break
                        System.out.write(buffer, 0, length)
                        System.out.flush()
                    }
                }
            } catch (e: IOException) {
                // the job is gone
            }
        }
    }

    /** Job control reports the last program's pid. A builtin job gets the shell's. */
    fun pid(): Long = lastProcess?.pid() ?: processes.lastOrNull()?.pid() ?: ProcessHandle.current().pid()
}

/** Starts commands and wires them together. Handles both programs and builtins. */
class CommandRunner(private val shell: Shell, private val builtins: Builtins) {
    private companion object {
        // In a pipeline each part is really a subshell, so these can't affect the shell.
        val ONLY_MEANINGFUL_IN_THE_SHELL = setOf("cd", "exit")
    }

    /** Where a command's output goes. A null file means "wherever the pipeline sends it". */
    private data class Outputs(val stdout: File?, val stderr: File?)

    fun start(commands: List<Command>, background: Boolean): RunningPipeline {
        val count = commands.size
        val processes = arrayOfNulls<Process>(count)
        val outputs = arrayOfNulls<Outputs>(count)

        // Start the programs first, so that everything has a stdin to write to below.
        for ((i, command) in commands.withIndex()) {
            outputs[i] = openRedirections(command)
            val targets = outputs[i]
            if (targets != null && isProgram(command)) {
                processes[i] = spawn(command, targets, i == 0, i == count - 1, background)
                if (processes[i] == null) outputs[i] = null // spawn complained, nothing left to run
            }
        }

        // Only a lone foreground builtin can touch the shell itself, and it has to run
        // right here on the main thread for exit and cd to work.
        val inline = count == 1 && !background
        var lastWorker: Thread? = null
        var heldOutput: InputStream? = null

        for ((i, command) in commands.withIndex()) {
            val hasNext = i + 1 < count
            val nextStdin = if (hasNext) processes[i + 1]?.outputStream else null
            val process = processes[i]
            if (process != null) {
                val output = process.inputStream
                if (nextStdin != null) {
                    daemon { pump(output, nextStdin) }
                } else if (hasNext) {
                    // Builtins never read stdin. Closing this makes the writer get
                    // SIGPIPE, which is how `ls | type exit` stays quiet.
                    closeQuietly(output)
                } else if (background && outputs[i]?.stdout == null) {
                    heldOutput = output
                }
                continue
            }

            val targets = outputs[i]
            val sink: OutputStream? = nextStdin ?: if (hasNext) OutputStream.nullOutputStream() else null
            if (inline) {
                runInternally(command, targets, sink, inSubshell = false)
            } else {
                val worker = daemon { runInternally(command, targets, sink, inSubshell = true) }
                if (!hasNext) lastWorker = worker
            }
        }

        return RunningPipeline(processes.filterNotNull(), processes[count - 1], lastWorker, heldOutput)
    }

    private fun isProgram(command: Command): Boolean {
        val name = command.argv.firstOrNull() ?: return false
        return name !in Builtins.NAMES && builtins.locate(name) != null
    }

    private fun spawn(command: Command, outputs: Outputs, first: Boolean, last: Boolean, background: Boolean): Process? {
        val stdin = when {
            !first -> Redirect.PIPE
            background -> Redirect.from(NO_INPUT)
            else -> Redirect.INHERIT
        }
        val stdout = when {
            outputs.stdout != null -> Redirect.appendTo(outputs.stdout)
            // A background job's output goes through us, so it can't beat its "[n] pid"
            // line: the JDK only returns from start() well after the program has begun.
            last && !background -> Redirect.INHERIT
            else -> Redirect.PIPE
        }
        val stderr = outputs.stderr?.let { Redirect.appendTo(it) } ?: Redirect.INHERIT
        return try {
            // argv[0] stays as typed: the JDK searches PATH with it, and the program
            // sees its own short name just like under a real shell.
            ProcessBuilder(command.argv)
                .directory(shell.workingDirectory.toFile())
                .redirectInput(stdin)
                .redirectOutput(stdout)
                .redirectError(stderr)
                .start()
        } catch (e: IOException) {
            System.err.print("${command.argv[0]}: ${e.message}\n")
            null
        }
    }

    /**
     * Creates or truncates every redirection target up front, the way a shell does
     * before it runs anything. After that all writers append, so `cmd > f 2> f` doesn't
     * have two streams overwriting each other. Null, after complaining, on failure.
     */
    private fun openRedirections(command: Command): Outputs? {
        var stdout: File? = null
        var stderr: File? = null
        for (redirection in command.redirections) {
            val file = shell.resolvePath(redirection.target).toFile()
            try {
                FileOutputStream(file, redirection.append).close()
            } catch (e: IOException) {
                System.err.print("${redirection.target}: ${describeOpenFailure(file)}\n")
                return null
            }
            if (redirection.fd == 2) stderr = file else stdout = file
        }
        return Outputs(stdout, stderr)
    }

    private fun describeOpenFailure(file: File): String {
        if (file.isDirectory) return "Is a directory"
        val parent = file.absoluteFile.parentFile
        return if (parent != null && Files.isDirectory(parent.toPath())) "Permission denied" else "No such file or directory"
    }

    /** Runs a builtin, or reports an unknown command, which obeys 2> just the same. */
    private fun runInternally(command: Command, outputs: Outputs?, sink: OutputStream?, inSubshell: Boolean) {
        if (outputs == null || command.argv.isEmpty()) {
            closeQuietly(sink)
            return
        }
        val name = command.argv[0]
        var out: PrintStream? = null
        var err: PrintStream? = null
        try {
            out = outputs.stdout?.let { openForAppend(it) }
                ?: sink?.let { PrintStream(it, true, Charsets.UTF_8) }
                ?: System.out
            err = outputs.stderr?.let { openForAppend(it) } ?: System.err
            if (name !in Builtins.NAMES) {
                err.print("$name: command not found\n")
            } else if (!(inSubshell && name in ONLY_MEANINGFUL_IN_THE_SHELL)) {
                builtins.run(command.argv, out, err)
            }
        } catch (e: IOException) {
            System.err.print("$name: ${e.message}\n")
        } finally {
            if (out != null && out !== System.out) out.close()
            if (err != null && err !== System.err) err.close()
            closeQuietly(sink)
        }
    }

    private fun openForAppend(file: File) = PrintStream(FileOutputStream(file, true), true, Charsets.UTF_8)

    /** Moves bytes along as they arrive. `tail -f | head` can't wait for a full buffer. */
    private fun pump(from: InputStream, to: OutputStream) {
        try {
            from.use { input ->
                to.use { output ->
                    val buffer = ByteArray(8192)
                    while (true) {
                        val length = input.read(buffer)
                        if (length < 0) break
                        output.write(buffer, 0, length)
                        output.flush()
                    }
                }
            }
        } catch (e: IOException) {
            // The reader has gone away. Closing our end gives the writer SIGPIPE.
        }
    }

    private fun daemon(task: () -> Unit): Thread = thread(isDaemon = true) { task() }

    private fun closeQuietly(closeable: Closeable?) {
        try {
            closeable?.close()
        } catch (e: IOException) {
            // Nothing useful to do about a failed close.
        }
    }
}

class JobTable {
    private data class Job(val number: Int, val pipeline: RunningPipeline, val command: String)

    private val jobs = mutableListOf<Job>()

    /** One above the highest number in use, so numbers free up as jobs finish. */
    @Synchronized
    fun add(pipeline: RunningPipeline, command: String): Int {
        val number = (jobs.lastOrNull()?.number ?: 0) + 1
        jobs.add(Job(number, pipeline, command))
        return number
    }

    /** What the jobs builtin prints. */
    fun listJobs(out: PrintStream) = report(out, includeRunning = true)

    /** Runs before each prompt, so finished jobs show up without anyone asking. */
    fun reportFinishedJobs(out: PrintStream) = report(out, includeRunning = false)

    @Synchronized
    private fun report(out: PrintStream, includeRunning: Boolean) {
        val finished = mutableListOf<Job>()
        for ((i, job) in jobs.withIndex()) {
            val marker = when (jobs.size - 1 - i) {
                0 -> '+'
                1 -> '-'
                else -> ' '
            }
            if (job.pipeline.isFinished) {
                out.print("[%d]%c  %-24s%s\n".format(job.number, marker, "Done", job.command))
                finished.add(job)
            } else if (includeRunning) {
                out.print("[%d]%c  %-24s%s\n".format(job.number, marker, "Running", job.command + " &"))
            }
        }
        finished.forEach { it.pipeline.stopStragglers() }
        jobs.removeAll(finished)
    }
}
