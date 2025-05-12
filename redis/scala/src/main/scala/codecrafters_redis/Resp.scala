package codecrafters_redis

import java.io.{BufferedInputStream, ByteArrayOutputStream, EOFException, IOException, InputStream}
import java.nio.charset.StandardCharsets

type Args = Vector[String]

// Strings here are Latin-1 (one char per byte), so arbitrary client bytes
// round-trip untouched.
object Resp {
  val OK: Array[Byte] = simple("OK")
  val NullBulk: Array[Byte] = bytes("$-1\r\n")
  val NullArray: Array[Byte] = bytes("*-1\r\n")
  val EmptyArray: Array[Byte] = bytes("*0\r\n")

  def simple(text: String): Array[Byte] = bytes(s"+$text\r\n")

  def error(message: String): Array[Byte] = bytes(s"-$message\r\n")

  def integer(value: Long): Array[Byte] = bytes(s":$value\r\n")

  def bulk(text: String): Array[Byte] =
    if (text == null) NullBulk else bytes("$" + text.length + "\r\n" + text + "\r\n")

  def bulk(text: Option[String]): Array[Byte] = text.fold(NullBulk)(bulk(_: String))

  def array(items: Seq[Array[Byte]]): Array[Byte] = {
    val out = new ByteArrayOutputStream()
    out.write(bytes("*" + items.size + "\r\n"))
    items.foreach(out.write(_))
    out.toByteArray
  }

  // Also exactly how a command looks on the wire.
  def bulkArray(items: Iterable[String]): Array[Byte] = array(items.toSeq.map(bulk(_: String)))

  def concat(parts: Seq[Array[Byte]]): Array[Byte] = {
    val out = new ByteArrayOutputStream()
    parts.foreach(out.write(_))
    out.toByteArray
  }

  def isError(reply: Array[Byte]): Boolean = reply != null && reply.nonEmpty && reply(0) == '-'.toByte

  def bytes(text: String): Array[Byte] = text.getBytes(StandardCharsets.ISO_8859_1)

  def string(data: Array[Byte]): String = new String(data, StandardCharsets.ISO_8859_1)
}

// Counts bytes read, for replication offsets.
final class RespReader(input: InputStream) {
  private val in = new BufferedInputStream(input)
  private var count = 0L

  def bytesRead: Long = count

  // None once the other side hangs up.
  def readCommand(): Option[Args] = {
    val first = read()
    if (first == -1) None
    else if (first != '*') {
      // Inline command, e.g. typed into telnet or nc.
      val line = first.toChar.toString + readLine()
      Some(line.trim.split("\\s+").filter(_.nonEmpty).toVector)
    } else {
      val n = readLine().toInt
      val args = Vector.newBuilder[String]
      for (_ <- 0 until n) {
        expect('$')
        val length = readLine().toInt
        args += Resp.string(readExactly(length))
        readExactly(2)
      }
      Some(args.result())
    }
  }

  def readLine(): String = {
    val line = new StringBuilder
    var b = read()
    while (b != '\n') {
      if (b == -1) throw new EOFException("connection closed mid-line")
      line.append(b.toChar)
      b = read()
    }
    if (line.nonEmpty && line.last == '\r') line.setLength(line.length - 1)
    line.toString
  }

  // Like a bulk string but without the trailing \r\n.
  def readSnapshot(): Array[Byte] = {
    expect('$')
    readExactly(readLine().toInt)
  }

  private def read(): Int = {
    val b = in.read()
    if (b >= 0) count += 1
    b
  }

  private def readExactly(length: Int): Array[Byte] = {
    val data = in.readNBytes(length)
    if (data.length < length) throw new EOFException("connection closed mid-value")
    count += length
    data
  }

  private def expect(expected: Char): Unit = {
    val b = read()
    if (b != expected) throw new IOException(s"protocol error: expected '$expected' but got $b")
  }
}
