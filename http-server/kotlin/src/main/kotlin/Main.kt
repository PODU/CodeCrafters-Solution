import java.io.IOException
import java.nio.file.Path
import kotlin.system.exitProcess

private const val DEFAULT_PORT = 4221

/** ./your_program.sh [--directory <dir>] */
fun main(args: Array<String>) {
    var directory: Path? = null
    var i = 0
    while (i < args.size) {
        if (args[i] == "--directory" && i + 1 < args.size) {
            directory = Path.of(args[i + 1])
            i += 2
        } else {
            System.err.println("usage: ./your_program.sh [--directory <dir>]")
            exitProcess(1)
        }
    }

    // PORT lets several servers run side by side locally; CodeCrafters always uses 4221.
    val port = System.getenv("PORT")?.toInt() ?: DEFAULT_PORT
    try {
        Server(Routes(directory)).serve(port)
    } catch (e: IOException) {
        System.err.println("Server stopped: ${e.message}")
        exitProcess(1)
    }
}
