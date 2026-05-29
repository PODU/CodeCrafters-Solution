import kotlin.system.exitProcess

private const val USAGE = "Usage: ./your_program.sh [-E] [-o] [-r] [--color=WHEN] PATTERN [FILE...]"

private fun fail(message: String?): Nothing {
    if (message != null) System.err.println("grep: $message")
    System.err.println(USAGE)
    exitProcess(2)
}

fun main(args: Array<String>) {
    val options = Options()
    var pattern: String? = null
    val files = mutableListOf<String>()
    var optionsOver = false

    var i = 0
    while (i < args.size) {
        val arg = args[i]
        if (optionsOver || !arg.startsWith("-") || arg == "-") {
            if (pattern == null) pattern = arg else files.add(arg)
        } else if (arg == "--") {
            optionsOver = true
        } else if (arg.startsWith("--color")) {
            val value = if (arg.startsWith("--color=")) arg.removePrefix("--color=") else "auto"
            options.color = when (value) {
                "always" -> Color.ALWAYS
                "never" -> Color.NEVER
                "auto" -> Color.AUTO
                else -> fail("invalid argument '$value' for '--color'")
            }
        } else if (arg == "-e" && i + 1 < args.size) {
            pattern = args[++i]
        } else {
            // Short flags can be bunched together, as in -oE.
            for (flag in arg.substring(1)) {
                when (flag) {
                    'E' -> {} // extended syntax is the only kind we speak
                    'o' -> options.onlyMatching = true
                    'r' -> options.recursive = true
                    else -> fail("invalid option -- '$flag'")
                }
            }
        }
        i++
    }
    if (pattern == null) fail(null)

    val regex = try {
        Pattern.compile(pattern)
    } catch (e: Pattern.PatternException) {
        System.err.println("grep: ${e.message}")
        exitProcess(2)
    }

    // The matcher recurses once per character it walks over, so give it a big stack for long lines.
    val grep = Grep(regex, options)
    var exitCode = 2
    val worker = Thread(null, { exitCode = grep.run(files) }, "grep", 512L * 1024 * 1024)
    worker.start()
    worker.join()
    exitProcess(exitCode)
}
