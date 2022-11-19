import java.io.EOFException
import java.io.IOException
import java.io.UncheckedIOException
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.channels.FileChannel
import java.nio.file.Files
import java.nio.file.Path
import java.nio.file.StandardOpenOption

/**
 * Reads RDB snapshots. Only string values are supported, which covers the
 * challenge. The file layout is described at https://rdb.fnordig.de/file_format.html
 */
class Rdb private constructor(data: ByteArray) {
    private val buffer = ByteBuffer.wrap(data)

    private fun readInto(db: Database) {
        val header = ByteArray(9)
        buffer.get(header)
        if (!Resp.string(header).startsWith("REDIS")) throw IOException("not an RDB file")

        var expiresAt: Long? = null
        while (buffer.hasRemaining()) {
            when (val opcode = buffer.get().toInt() and 0xFF) {
                METADATA -> {
                    readString() // name
                    readString() // value
                }
                SELECT_DB -> readLength()
                RESIZE_DB -> {
                    readLength() // how many keys
                    readLength() // how many of them expire
                }
                EXPIRE_SECONDS -> expiresAt = (buffer.order(ByteOrder.LITTLE_ENDIAN).int.toLong() and 0xFFFFFFFFL) * 1000
                EXPIRE_MILLIS -> expiresAt = buffer.order(ByteOrder.LITTLE_ENDIAN).long
                END -> return // a checksum follows, which we don't bother checking
                STRING_VALUE -> {
                    val key = readString()
                    val value = readString()
                    val deadline = expiresAt
                    if (deadline == null || deadline > System.currentTimeMillis()) {
                        db.put(key, value)
                        db.expireAt(key, deadline)
                    }
                    expiresAt = null
                }
                else -> throw IOException("unsupported RDB value type $opcode")
            }
        }
    }

    /**
     * The top two bits of the first byte say how the length is stored: 6 bits,
     * 14 bits, or a full 4 bytes. 0b11 means it's one of the special string
     * encodings instead, which readString deals with.
     */
    private fun readLength(): Int {
        val first = buffer.get().toInt() and 0xFF
        return when (first ushr 6) {
            0 -> first and 0x3F
            1 -> ((first and 0x3F) shl 8) or (buffer.get().toInt() and 0xFF)
            2 -> buffer.order(ByteOrder.BIG_ENDIAN).int
            else -> throw IOException("expected a length but found encoding ${first and 0x3F}")
        }
    }

    private fun readString(): String {
        val first = buffer.get(buffer.position()).toInt() and 0xFF
        if (first ushr 6 == 3) {
            buffer.get()
            // Small numbers are stored as little-endian integers rather than text.
            return when (first and 0x3F) {
                0 -> buffer.get().toString()
                1 -> buffer.order(ByteOrder.LITTLE_ENDIAN).short.toString()
                2 -> buffer.order(ByteOrder.LITTLE_ENDIAN).int.toString()
                else -> throw IOException("LZF-compressed strings aren't supported")
            }
        }
        val bytes = ByteArray(readLength())
        buffer.get(bytes)
        return Resp.string(bytes)
    }

    companion object {
        private const val METADATA = 0xFA
        private const val RESIZE_DB = 0xFB
        private const val EXPIRE_MILLIS = 0xFC
        private const val EXPIRE_SECONDS = 0xFD
        private const val SELECT_DB = 0xFE
        private const val END = 0xFF
        private const val STRING_VALUE = 0x00

        /** A missing file just means we start out empty. */
        fun load(file: Path, db: Database) {
            if (Files.isRegularFile(file)) load(Files.readAllBytes(file), db)
        }

        fun load(data: ByteArray, db: Database) = Rdb(data).readInto(db)
    }
}

/**
 * The append-only file: every write, in the same format clients send it, so it
 * can be replayed after a restart. A manifest next to it says which file is the
 * one currently being written to.
 */
class Aof private constructor(private val channel: FileChannel, private val syncEveryWrite: Boolean) {
    fun append(command: List<String>) {
        try {
            channel.write(ByteBuffer.wrap(Resp.bulkArray(command)))
            // "always" means it must be on disk before the client hears back.
            if (syncEveryWrite) channel.force(false)
        } catch (e: IOException) {
            throw UncheckedIOException("couldn't write to the append-only file", e)
        }
    }

    companion object {
        /** Sets up the directory, manifest and file if they're missing, and replays whatever is already there. */
        fun open(config: Config, replay: (List<String>) -> Unit): Aof {
            val directory = Path.of(config["dir"]!!, config["appenddirname"]!!)
            val baseName = config["appendfilename"]!!
            val manifest = directory.resolve("$baseName.manifest")

            val fileName: String
            if (Files.exists(manifest)) {
                fileName = incrementalFileIn(manifest, baseName)
            } else {
                Files.createDirectories(directory)
                fileName = "$baseName.1.incr.aof"
                Files.write(directory.resolve(fileName), ByteArray(0))
                Files.writeString(manifest, "file $fileName seq 1 type i\n")
            }

            val file = directory.resolve(fileName)
            if (Files.exists(file)) replayFrom(file, replay)
            val channel = FileChannel.open(file, StandardOpenOption.CREATE, StandardOpenOption.WRITE, StandardOpenOption.APPEND)
            return Aof(channel, config["appendfsync"].equals("always", ignoreCase = true))
        }

        /** Manifest lines look like: file appendonly.aof.1.incr.aof seq 1 type i */
        private fun incrementalFileIn(manifest: Path, baseName: String): String {
            var found: String? = null
            for (line in Files.readAllLines(manifest)) {
                val words = line.trim().split(Regex("\\s+"))
                var name: String? = null
                var type: String? = null
                var i = 0
                while (i + 1 < words.size) {
                    when (words[i]) {
                        "file" -> name = words[i + 1]
                        "type" -> type = words[i + 1]
                    }
                    i += 2
                }
                if (type == "i" && name != null) found = name // if there are several, the last one is the newest
            }
            return found ?: "$baseName.1.incr.aof"
        }

        private fun replayFrom(file: Path, replay: (List<String>) -> Unit) {
            try {
                Files.newInputStream(file).use { input ->
                    val reader = RespReader(input)
                    while (true) {
                        val command = reader.readCommand() ?: break
                        if (command.isNotEmpty()) replay(command)
                    }
                }
            } catch (e: EOFException) {
                // A crash can leave half a command at the end. Everything before it still counts.
            }
        }
    }
}
