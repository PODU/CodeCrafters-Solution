import java.nio.file.Path

/** Startup settings. Anything passed as --name value lands here and can be read back with CONFIG GET. */
class Config private constructor() {
    private val values = linkedMapOf(
        "port" to "6379",
        "dir" to Path.of("").toAbsolutePath().toString(),
        "dbfilename" to "dump.rdb",
        "appendonly" to "no",
        "appenddirname" to "appendonlydir",
        "appendfilename" to "appendonly.aof",
        "appendfsync" to "everysec",
    )

    /** Null for settings we've never heard of. */
    operator fun get(name: String): String? = values[name.lowercase()]

    val port: Int get() = values.getValue("port").toInt()

    val appendOnly: Boolean get() = values["appendonly"].equals("yes", ignoreCase = true)

    /** "host port" when we're a replica, otherwise null. */
    val replicaOf: String? get() = values["replicaof"]

    companion object {
        fun fromArgs(args: Array<String>): Config {
            val config = Config()
            var i = 0
            while (i + 1 < args.size) {
                if (args[i].startsWith("--")) {
                    config.values[args[i].substring(2).lowercase()] = args[i + 1]
                }
                i += 2
            }
            return config
        }
    }
}
