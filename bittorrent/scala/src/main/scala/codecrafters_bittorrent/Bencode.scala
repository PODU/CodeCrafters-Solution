package codecrafters_bittorrent

import java.io.ByteArrayOutputStream
import java.nio.charset.StandardCharsets.{ISO_8859_1, US_ASCII}
import scala.collection.immutable.SortedMap

/**
 * A decoded bencode value. Strings stay as raw bytes, since they're often
 * binary (piece hashes, for one). Dictionary keys are Latin-1 strings, so every
 * byte survives, and they're kept sorted, so re-encoding gives back the exact
 * bytes. The info hash depends on that.
 */
enum BValue:
  case BString(bytes: Array[Byte])
  case BInt(value: Long)
  case BList(items: List[BValue])
  case BDict(entries: SortedMap[String, BValue])

  def asBytes: Array[Byte] = this match
    case BValue.BString(bytes) => bytes
    case _                     => throw new IllegalArgumentException(s"expected a byte string, got $kind")

  def asLong: Long = this match
    case BValue.BInt(value) => value
    case _                  => throw new IllegalArgumentException(s"expected an integer, got $kind")

  def asDict: SortedMap[String, BValue] = this match
    case BValue.BDict(entries) => entries
    case _                     => throw new IllegalArgumentException(s"expected a dictionary, got $kind")

  def field(key: String): BValue =
    asDict.getOrElse(key, throw new IllegalArgumentException(s"dictionary has no \"$key\" key"))

  private def kind: String = this match
    case BValue.BString(_) => "a byte string"
    case BValue.BInt(_)    => "an integer"
    case BValue.BList(_)   => "a list"
    case BValue.BDict(_)   => "a dictionary"

object Bencode:
  def dict(entries: (String, BValue)*): BValue = BValue.BDict(SortedMap(entries*))

  def decode(data: Array[Byte]): BValue =
    val decoder = new Decoder(data)
    val value = decoder.next()
    if decoder.position != data.length then
      throw new IllegalArgumentException(s"trailing data after bencoded value at byte ${decoder.position}")
    value

  /** Decodes one value from the start, and reports where it ended. Some messages have raw bytes after it. */
  def decodePrefix(data: Array[Byte]): (BValue, Int) =
    val decoder = new Decoder(data)
    (decoder.next(), decoder.position)

  private final class Decoder(data: Array[Byte]):
    var position = 0

    def next(): BValue = peek() match
      case 'i' =>
        position += 1
        BValue.BInt(readUntil('e').toLong)
      case 'l' =>
        position += 1
        val items = List.newBuilder[BValue]
        while peek() != 'e' do items += next()
        position += 1
        BValue.BList(items.result())
      case 'd' =>
        position += 1
        var entries = SortedMap.empty[String, BValue]
        while peek() != 'e' do
          val key = new String(next().asBytes, ISO_8859_1)
          entries = entries.updated(key, next())
        position += 1
        BValue.BDict(entries)
      case digit if digit >= '0' && digit <= '9' =>
        val length = readUntil(':').toInt
        if length < 0 || position + length > data.length then
          throw new IllegalArgumentException("string runs past the end of the data")
        val bytes = java.util.Arrays.copyOfRange(data, position, position + length)
        position += length
        BValue.BString(bytes)
      case other =>
        throw new IllegalArgumentException(s"unexpected byte '$other' at position $position")

    private def peek(): Char =
      if position >= data.length then throw new IllegalArgumentException("unexpected end of bencoded data")
      (data(position) & 0xff).toChar

    private def readUntil(terminator: Char): String =
      val start = position
      while peek() != terminator do position += 1
      val text = new String(data, start, position - start, US_ASCII)
      position += 1
      text

  def encode(value: BValue): Array[Byte] =
    val out = new ByteArrayOutputStream()
    write(value, out)
    out.toByteArray

  private def write(value: BValue, out: ByteArrayOutputStream): Unit = value match
    case BValue.BString(bytes) =>
      out.writeBytes(s"${bytes.length}:".getBytes(US_ASCII))
      out.writeBytes(bytes)
    case BValue.BInt(number) =>
      out.writeBytes(s"i${number}e".getBytes(US_ASCII))
    case BValue.BList(items) =>
      out.write('l'.toInt)
      items.foreach(write(_, out))
      out.write('e'.toInt)
    case BValue.BDict(entries) =>
      out.write('d'.toInt)
      // Bencode wants keys in byte order. A sorted map of Latin-1 strings already is.
      for (key, item) <- entries do
        write(BValue.BString(key.getBytes(ISO_8859_1)), out)
        write(item, out)
      out.write('e'.toInt)
