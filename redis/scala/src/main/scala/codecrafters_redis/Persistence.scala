package codecrafters_redis

import java.io.{EOFException, IOException, UncheckedIOException}
import java.nio.{ByteBuffer, ByteOrder}
import java.nio.channels.FileChannel
import java.nio.file.{Files, Path, StandardOpenOption}
import scala.jdk.CollectionConverters.*

// String values only, which is all the challenge needs.
// Format: https://rdb.fnordig.de/file_format.html
final class Rdb private (data: Array[Byte]) {
  import Rdb.*

  private val buffer = ByteBuffer.wrap(data)

  private def readInto(db: Database): Unit = {
    val header = new Array[Byte](9)
    buffer.get(header)
    if (!Resp.string(header).startsWith("REDIS")) throw new IOException("not an RDB file")

    var expiresAt: Option[Long] = None
    var done = false
    while (!done && buffer.hasRemaining) {
      (buffer.get() & 0xff) match {
        case Metadata =>
          readString() // name
          readString() // value
        case SelectDb => readLength()
        case ResizeDb =>
          readLength() // how many keys
          readLength() // how many of them expire
        case ExpireSeconds => expiresAt = Some((buffer.order(ByteOrder.LITTLE_ENDIAN).getInt & 0xffffffffL) * 1000)
        case ExpireMillis => expiresAt = Some(buffer.order(ByteOrder.LITTLE_ENDIAN).getLong)
        case End => done = true // a checksum follows, which we don't bother checking
        case StringValue =>
          val key = readString()
          val value = readString()
          if (expiresAt.forall(_ > System.currentTimeMillis())) {
            db.put(key, value)
            db.expireAt(key, expiresAt)
          }
          expiresAt = None
        case opcode => throw new IOException(s"unsupported RDB value type $opcode")
      }
    }
  }

  // Top two bits: 00 = 6-bit, 01 = 14-bit, 10 = 4-byte length. 11 is a special
  // string encoding, handled in readString.
  private def readLength(): Int = {
    val first = buffer.get() & 0xff
    (first >>> 6) match {
      case 0 => first & 0x3f
      case 1 => ((first & 0x3f) << 8) | (buffer.get() & 0xff)
      case 2 => buffer.order(ByteOrder.BIG_ENDIAN).getInt
      case _ => throw new IOException(s"expected a length but found encoding ${first & 0x3f}")
    }
  }

  private def readString(): String = {
    val first = buffer.get(buffer.position()) & 0xff
    if ((first >>> 6) == 3) {
      buffer.get()
      // Small numbers are stored as little-endian integers rather than text.
      (first & 0x3f) match {
        case 0 => buffer.get().toInt.toString
        case 1 => buffer.order(ByteOrder.LITTLE_ENDIAN).getShort.toInt.toString
        case 2 => buffer.order(ByteOrder.LITTLE_ENDIAN).getInt.toString
        case _ => throw new IOException("LZF-compressed strings aren't supported")
      }
    } else {
      val bytes = new Array[Byte](readLength())
      buffer.get(bytes)
      Resp.string(bytes)
    }
  }
}

object Rdb {
  private final val Metadata = 0xfa
  private final val ResizeDb = 0xfb
  private final val ExpireMillis = 0xfc
  private final val ExpireSeconds = 0xfd
  private final val SelectDb = 0xfe
  private final val End = 0xff
  private final val StringValue = 0x00

  // No file just means an empty start.
  def load(file: Path, db: Database): Unit = if (Files.isRegularFile(file)) load(Files.readAllBytes(file), db)

  def load(data: Array[Byte], db: Database): Unit = new Rdb(data).readInto(db)
}

// Writes are logged in RESP, exactly as clients send them, for replay on
// restart. The manifest beside it names the file currently being appended to.
final class Aof private (channel: FileChannel, syncEveryWrite: Boolean) {
  def append(command: Args): Unit = {
    try {
      channel.write(ByteBuffer.wrap(Resp.bulkArray(command)))
      // "always" means it must be on disk before the client hears back.
      if (syncEveryWrite) channel.force(false)
    } catch {
      case e: IOException => throw new UncheckedIOException("couldn't write to the append-only file", e)
    }
  }
}

object Aof {
  // Creates the directory, manifest and file if missing, and replays what's already there.
  def open(config: Config, replay: Args => Unit): Aof = {
    val directory = Path.of(config("dir"), config("appenddirname"))
    val baseName = config("appendfilename")
    val manifest = directory.resolve(s"$baseName.manifest")

    val fileName =
      if (Files.exists(manifest)) incrementalFileIn(manifest, baseName)
      else {
        Files.createDirectories(directory)
        val name = s"$baseName.1.incr.aof"
        Files.write(directory.resolve(name), Array.emptyByteArray)
        Files.writeString(manifest, s"file $name seq 1 type i\n")
        name
      }

    val file = directory.resolve(fileName)
    if (Files.exists(file)) replayFrom(file, replay)
    val channel = FileChannel.open(file, StandardOpenOption.CREATE, StandardOpenOption.WRITE, StandardOpenOption.APPEND)
    new Aof(channel, config("appendfsync").equalsIgnoreCase("always"))
  }

  // e.g. "file appendonly.aof.1.incr.aof seq 1 type i"
  private def incrementalFileIn(manifest: Path, baseName: String): String = {
    val incremental = Files.readAllLines(manifest).asScala.flatMap { line =>
      val fields = line.trim.split("\\s+").grouped(2).collect { case Array(k, v) => k -> v }.toMap
      if (fields.get("type").contains("i")) fields.get("file") else None
    }
    // If there are several, the last one is the newest.
    incremental.lastOption.getOrElse(s"$baseName.1.incr.aof")
  }

  private def replayFrom(file: Path, replay: Args => Unit): Unit = {
    val input = Files.newInputStream(file)
    try {
      val reader = new RespReader(input)
      var command = reader.readCommand()
      while (command.isDefined) {
        command.foreach(c => if (c.nonEmpty) replay(c))
        command = reader.readCommand()
      }
    } catch {
      case _: EOFException => // a crash can leave half a command at the end; everything before it still counts
    } finally input.close()
  }
}
