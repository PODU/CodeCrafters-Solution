package codecrafters_kafka

import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer
import java.nio.charset.StandardCharsets.UTF_8

// Big-endian throughout. "Compact" types (flexible versions) store length + 1
// as an unsigned varint, so 0 can mean null.
final class WireReader private (buffer: ByteBuffer):
  def this(data: Array[Byte]) = this(ByteBuffer.wrap(data))
  def this(data: Array[Byte], offset: Int, length: Int) = this(ByteBuffer.wrap(data, offset, length))

  def position: Int = buffer.position()
  def position_=(value: Int): Unit = buffer.position(value)

  def int8(): Byte = buffer.get()
  def int16(): Short = buffer.getShort()
  def int32(): Int = buffer.getInt()
  def int64(): Long = buffer.getLong()
  def uuid(): Array[Byte] = bytes(16)

  def bytes(count: Int): Array[Byte] =
    val out = new Array[Byte](count)
    buffer.get(out)
    out

  def unsignedVarint(): Int = unsignedVarlong().toInt

  private def unsignedVarlong(): Long =
    var value = 0L
    var shift = 0
    var more = true
    while more do
      val b = buffer.get() & 0xff
      value |= (b & 0x7fL) << shift
      more = (b & 0x80) != 0
      shift += 7
    value

  // Zigzag: 0, -1, 1, -2, ...
  def varint(): Int =
    val raw = unsignedVarint()
    (raw >>> 1) ^ -(raw & 1)

  def varlong(): Long =
    val raw = unsignedVarlong()
    (raw >>> 1) ^ -(raw & 1L)

  // Old-style: int16 length, -1 for null.
  def nullableString(): Option[String] =
    val length = int16().toInt
    Option.when(length >= 0)(String(bytes(length), UTF_8))

  def compactString(): Option[String] =
    val length = unsignedVarint() - 1
    Option.when(length >= 0)(String(bytes(length), UTF_8))

  def compactArrayLength(): Int = unsignedVarint() - 1

  // null reads as empty.
  def compactArray[T](readItem: => T): Vector[T] =
    Vector.fill(math.max(compactArrayLength(), 0))(readItem)

  def compactBytes(): Option[Array[Byte]] =
    val length = unsignedVarint() - 1
    Option.when(length >= 0)(bytes(length))

  // We don't use any tagged fields, so just step over them.
  def skipTaggedFields(): Unit =
    for _ <- 0 until unsignedVarint() do
      unsignedVarint() // tag
      bytes(unsignedVarint())

final class WireWriter:
  private val out = ByteArrayOutputStream()

  def int8(value: Int): WireWriter = { out.write(value); this }
  def bool(value: Boolean): WireWriter = int8(if value then 1 else 0)
  def int16(value: Int): WireWriter = bytes(ByteBuffer.allocate(2).putShort(value.toShort).array())
  def int32(value: Int): WireWriter = bytes(ByteBuffer.allocate(4).putInt(value).array())
  def int64(value: Long): WireWriter = bytes(ByteBuffer.allocate(8).putLong(value).array())
  def bytes(value: Array[Byte]): WireWriter = { out.write(value, 0, value.length); this }
  def uuid(value: Array[Byte]): WireWriter = bytes(value)

  def unsignedVarint(value: Int): WireWriter =
    var v = value
    while (v & ~0x7f) != 0 do
      out.write((v & 0x7f) | 0x80)
      v >>>= 7
    out.write(v)
    this

  def compactString(text: Option[String]): WireWriter = text match
    case None => unsignedVarint(0)
    case Some(s) => compactBytes(Some(s.getBytes(UTF_8)))

  def compactString(text: String): WireWriter = compactString(Some(text))

  // null -> 0, empty -> 1. They're not the same thing.
  def compactBytes(value: Option[Array[Byte]]): WireWriter = value match
    case None => unsignedVarint(0)
    case Some(b) => unsignedVarint(b.length + 1).bytes(b)

  def compactArray[T](items: Seq[T])(writeItem: T => Unit): WireWriter =
    unsignedVarint(items.size + 1)
    items.foreach(writeItem)
    this

  def compactInt32Array(items: Seq[Int]): WireWriter = compactArray(items)(i => int32(i))

  // Ends every flexible-version structure.
  def emptyTaggedFields(): WireWriter = unsignedVarint(0)

  def toByteArray: Array[Byte] = out.toByteArray
