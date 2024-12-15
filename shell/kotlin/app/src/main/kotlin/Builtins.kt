import java.io.File
import java.io.IOException
import java.io.PrintStream
import java.nio.file.Files
import java.nio.file.NoSuchFileException

/** Thrown by the exit builtin and caught by the main loop, which does the cleanup. */
class ExitRequest(val status: Int) : RuntimeException(null, null, false, false)

/** Looks through the directories in PATH. */
object PathSearch {
    private fun directories(): List<String> =
        System.getenv("PATH")?.split(File.pathSeparator)?.filter { it.isNotEmpty() } ?: emptyList()

    fun isExecutableFile(file: File) = file.isFile && file.canExecute()

    /** Full path of the first executable with this name, or null. */
    fun findExecutable(name: String): String? =
        directories().map { File(it, name) }.firstOrNull(::isExecutableFile)?.path

    fun executablesStartingWith(prefix: String): List<String> =
        directories().flatMap { dir ->
            // listFiles is null for directories that don't exist, which PATH often has.
            File(dir).listFiles { _, name -> name.startsWith(prefix) }.orEmpty()
                .filter(::isExecutableFile)
                .map { it.name }
        }
}

class Builtins(private val shell: Shell) {
    companion object {
        val NAMES = setOf("cd", "complete", "declare", "echo", "exit", "history", "jobs", "pwd", "type")
    }

    fun run(argv: List<String>, out: PrintStream, err: PrintStream) {
        val args = argv.drop(1)
        when (argv[0]) {
            "cd" -> cd(args, err)
            "complete" -> complete(args, out, err)
            "declare" -> declare(args, out, err)
            "echo" -> out.print(args.joinToString(" ") + "\n")
            "exit" -> throw ExitRequest(args.firstOrNull()?.let { it.toIntOrNull() ?: 2 } ?: 0)
            "history" -> history(args, out, err)
            "jobs" -> shell.jobs.listJobs(out)
            "pwd" -> out.print("${shell.workingDirectory}\n")
            "type" -> type(args, out, err)
            else -> throw IllegalArgumentException(argv[0])
        }
    }

    /** Where running this name would land: a PATH search, unless it already has a slash. */
    fun locate(name: String): String? {
        if ('/' !in name) return PathSearch.findExecutable(name)
        val file = shell.resolvePath(name).toFile()
        return if (PathSearch.isExecutableFile(file)) file.path else null
    }

    private fun type(names: List<String>, out: PrintStream, err: PrintStream) {
        for (name in names) {
            val location = if (name in NAMES) null else locate(name)
            when {
                name in NAMES -> out.print("$name is a shell builtin\n")
                location != null -> out.print("$name is $location\n")
                else -> err.print("$name: not found\n")
            }
        }
    }

    private fun cd(args: List<String>, err: PrintStream) {
        val target = args.firstOrNull() ?: shell.variable("HOME")
        if (target == null) {
            err.print("cd: HOME not set\n")
            return
        }
        // normalize() rather than toRealPath(), so pwd shows the path the user went
        // through instead of wherever the symlinks ended up.
        val directory = shell.resolvePath(target).normalize()
        when {
            Files.isDirectory(directory) -> shell.workingDirectory = directory
            Files.exists(directory) -> err.print("cd: $target: Not a directory\n")
            else -> err.print("cd: $target: No such file or directory\n")
        }
    }

    private fun history(args: List<String>, out: PrintStream, err: PrintStream) {
        val history = shell.history
        val option = args.firstOrNull() ?: return history.print(out, Int.MAX_VALUE)
        when {
            option in setOf("-r", "-w", "-a") -> {
                val file = args.getOrNull(1) ?: System.getenv("HISTFILE")
                if (file == null) {
                    err.print("history: $option: needs a file name\n")
                    return
                }
                val path = shell.resolvePath(file)
                try {
                    when (option) {
                        "-r" -> history.readFrom(path)
                        "-w" -> history.writeTo(path)
                        else -> history.appendUnsavedTo(path)
                    }
                } catch (e: NoSuchFileException) {
                    err.print("history: $file: No such file or directory\n")
                } catch (e: IOException) {
                    err.print("history: $file: ${e.message}\n")
                }
            }
            option == "-c" -> history.clear()
            option.all { it.isDigit() } && option.toIntOrNull() != null -> history.print(out, option.toInt())
            else -> err.print("history: $option: numeric argument required\n")
        }
    }

    private fun complete(args: List<String>, out: PrintStream, err: PrintStream) {
        val scripts = shell.completionScripts
        val option = args.firstOrNull() ?: "-p"
        val names = args.drop(1)
        when (option) {
            "-C" -> {
                if (names.size < 2) {
                    err.print("complete: usage: complete -C script name [name ...]\n")
                    return
                }
                for (name in names.drop(1)) scripts[name] = names[0]
            }
            "-r" -> {
                if (names.isEmpty()) scripts.clear()
                names.forEach { scripts.remove(it) }
            }
            "-p" -> (names.ifEmpty { scripts.keys.sorted() }).forEach { name ->
                val script = scripts[name]
                if (script == null) {
                    err.print("complete: $name: no completion specification\n")
                } else {
                    out.print("complete -C '$script' $name\n")
                }
            }
            else -> err.print("complete: $option: invalid option\n")
        }
    }

    private fun declare(args: List<String>, out: PrintStream, err: PrintStream) {
        val variables = shell.variables
        when {
            args.isEmpty() || args == listOf("-p") -> variables.keys.forEach { describe(it, out, err) }
            args[0] == "-p" -> args.drop(1).forEach { describe(it, out, err) }
            else -> for (assignment in args) {
                val name = assignment.substringBefore('=')
                when {
                    !isValidName(name) -> err.print("declare: `$assignment': not a valid identifier\n")
                    '=' in assignment -> variables[name] = assignment.substringAfter('=')
                    name !in variables -> variables[name] = null // declared, but with no value yet
                }
            }
        }
    }

    private fun describe(name: String, out: PrintStream, err: PrintStream) {
        val env = System.getenv(name)
        when {
            name in shell.variables -> {
                val value = shell.variables[name]
                out.print("declare -- $name" + (if (value == null) "" else "=\"${escape(value)}\"") + "\n")
            }
            env != null -> out.print("declare -x $name=\"${escape(env)}\"\n")
            else -> err.print("declare: $name: not found\n")
        }
    }

    private fun escape(value: String) = value.replace(Regex("([\\\\\"\$`])"), "\\\\$1")
}
