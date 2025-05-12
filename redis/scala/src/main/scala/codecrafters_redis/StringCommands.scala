package codecrafters_redis

import java.util.regex.Pattern
import scala.collection.mutable

// Strings, plus the generic key commands.
final class StringCommands(db: Database) {
  def register(handlers: mutable.Map[String, Handler]): Unit = {
    handlers("SET") = set
    handlers("GET") = (_, args) => Resp.bulk(db.typed[String](args(1)))
    handlers("DEL") = del
    handlers("INCR") = incr
    handlers("TYPE") = (_, args) => Resp.simple(db.typeOf(args(1)))
    handlers("KEYS") = keys
  }

  private def set(client: Client, args: Args): Array[Byte] = {
    val key = args(1)
    val value = args(2)
    var deadline: Option[Long] = None
    var i = 3
    while (i < args.size) {
      args(i).toUpperCase match {
        case "EX" =>
          i += 1
          deadline = Some(System.currentTimeMillis() + args(i).toLong * 1000)
        case "PX" =>
          i += 1
          deadline = Some(System.currentTimeMillis() + args(i).toLong)
        case _ => throw new CommandError("ERR syntax error")
      }
      i += 1
    }
    db.put(key, value)
    db.expireAt(key, deadline)
    Resp.OK
  }

  private def del(client: Client, args: Args): Array[Byte] = {
    if (args.size < 2) throw new IndexOutOfBoundsException()
    Resp.integer(args.drop(1).count(db.remove))
  }

  private def incr(client: Client, args: Args): Array[Byte] = {
    val key = args(1)
    val value =
      try Math.addExact(db.typed[String](key).fold(0L)(_.toLong), 1L)
      catch {
        case _: NumberFormatException | _: ArithmeticException =>
          throw new CommandError("ERR value is not an integer or out of range")
      }
    db.put(key, value.toString)
    Resp.integer(value)
  }

  private def keys(client: Client, args: Args): Array[Byte] = {
    val pattern = StringCommands.globToRegex(args(1))
    Resp.bulkArray(db.keys.filter(key => pattern.matcher(key).matches()))
  }
}

object StringCommands {
  // * any, ? one char, [abc] set, \ escape
  def globToRegex(glob: String): Pattern = {
    val regex = new StringBuilder
    var i = 0
    while (i < glob.length) {
      glob.charAt(i) match {
        case '*' => regex.append(".*")
        case '?' => regex.append('.')
        case '[' =>
          val close = glob.indexOf(']', i + 1)
          if (close < 0) regex.append("\\[")
          else {
            val set = glob.substring(i + 1, close).replace("\\", "\\\\")
            regex.append('[').append(if (set.startsWith("^")) "\\" + set else set).append(']')
            i = close
          }
        case '\\' =>
          if (i + 1 < glob.length) {
            i += 1
            regex.append(Pattern.quote(glob.charAt(i).toString))
          }
        case c => regex.append(Pattern.quote(c.toString))
      }
      i += 1
    }
    Pattern.compile(regex.toString, Pattern.DOTALL)
  }
}

// Bitmaps are just strings; bit 0 is the high bit of the first byte.
final class BitmapCommands(db: Database) {
  // Real Redis stops at 512MB strings, which is 2^32 bits.
  private val MaxOffset = (1L << 32) - 1

  def register(handlers: mutable.Map[String, Handler]): Unit = {
    handlers("SETBIT") = setBit
    handlers("GETBIT") = getBit
    handlers("STRLEN") = (_, args) => Resp.integer(bytesOf(args(1)).length.toLong)
    handlers("BITCOUNT") = bitCount
    handlers("BITOP") = bitOp
  }

  private def setBit(client: Client, args: Args): Array[Byte] = {
    val key = args(1)
    val offset = parseOffset(args(2))
    val bit = args(3)
    if (bit != "0" && bit != "1") throw new CommandError("ERR bit is not an integer or out of range")

    var bytes = bytesOf(key)
    val index = (offset >>> 3).toInt
    if (index >= bytes.length) bytes = java.util.Arrays.copyOf(bytes, index + 1) // new bytes come in as zeros
    val mask = 0x80 >>> (offset & 7).toInt
    val previous = if ((bytes(index) & mask) != 0) 1L else 0L
    bytes(index) = (if (bit == "1") bytes(index) | mask else bytes(index) & ~mask).toByte
    db.put(key, Resp.string(bytes))
    Resp.integer(previous)
  }

  private def getBit(client: Client, args: Args): Array[Byte] = {
    val bytes = bytesOf(args(1))
    val offset = parseOffset(args(2))
    if ((offset >>> 3) >= bytes.length) Resp.integer(0)
    else Resp.integer(if ((bytes((offset >>> 3).toInt) & (0x80 >>> (offset & 7).toInt)) != 0) 1 else 0)
  }

  private def bitCount(client: Client, args: Args): Array[Byte] = {
    val bytes = bytesOf(args(1))
    var start = 0
    var end = bytes.length - 1
    if (args.size >= 4) {
      // Byte positions, inclusive, and negative ones count back from the end.
      start = clamp(args(2).toLong, bytes.length)
      end = math.min(clamp(args(3).toLong, bytes.length), bytes.length - 1)
    }
    var count = 0L
    for (i <- start to end) count += Integer.bitCount(bytes(i) & 0xff)
    Resp.integer(count)
  }

  private def bitOp(client: Client, args: Args): Array[Byte] = {
    val operation = args(1).toUpperCase
    val destination = args(2)
    val sources = args.drop(3)
    if (sources.isEmpty) throw new IndexOutOfBoundsException()
    if (operation == "NOT" && sources.size != 1) throw new CommandError("ERR BITOP NOT must be called with a single source key.")
    if (!Set("AND", "OR", "XOR", "NOT").contains(operation)) throw new CommandError("ERR syntax error")

    val inputs = sources.map(bytesOf)
    val length = inputs.map(_.length).max
    val out = Array.tabulate[Byte](length) { i =>
      // Shorter inputs act as if they were padded out with zero bytes.
      val combined = inputs.tail.foldLeft(byteAt(inputs.head, i)) { (acc, input) =>
        operation match {
          case "AND" => acc & byteAt(input, i)
          case "OR" => acc | byteAt(input, i)
          case _ => acc ^ byteAt(input, i)
        }
      }
      (if (operation == "NOT") ~combined else combined).toByte
    }

    if (length == 0) db.remove(destination)
    else {
      db.put(destination, Resp.string(out))
      db.expireAt(destination, None)
    }
    Resp.integer(length.toLong)
  }

  private def bytesOf(key: String): Array[Byte] = db.typed[String](key).fold(Array.emptyByteArray)(Resp.bytes)

  private def byteAt(bytes: Array[Byte], index: Int): Int = if (index < bytes.length) bytes(index) & 0xff else 0

  private def clamp(index: Long, length: Int): Int = {
    val resolved = if (index < 0) index + length else index
    math.max(0L, math.min(resolved, Int.MaxValue.toLong)).toInt
  }

  private def parseOffset(text: String): Long =
    text.toLongOption.filter(offset => offset >= 0 && offset <= MaxOffset)
      .getOrElse(throw new CommandError("ERR bit offset is not an integer or out of range"))
}
