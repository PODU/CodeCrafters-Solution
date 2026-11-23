import java.nio.file.Files
import java.nio.file.Path
import java.util.Properties

private const val PORT = 9092
private const val DEFAULT_LOG_DIRECTORY = "/tmp/kraft-combined-logs"

fun main(args: Array<String>) {
    val logDirectory = args.firstOrNull()?.let { logDirectoryFrom(Path.of(it)) } ?: Path.of(DEFAULT_LOG_DIRECTORY)
    Broker(PORT, logDirectory).run()
}

/** Takes log.dirs from server.properties, the same place a real broker looks. */
private fun logDirectoryFrom(propertiesFile: Path): Path {
    val properties = Properties()
    if (Files.isRegularFile(propertiesFile)) {
        Files.newBufferedReader(propertiesFile).use { properties.load(it) }
    }
    // log.dirs can list several directories. We only ever use the first.
    val directories = properties.getProperty("log.dirs", DEFAULT_LOG_DIRECTORY)
    return Path.of(directories.split(",").first().trim())
}
