package codecrafters_sqlite

import java.nio.charset.Charset

// A header of serial types, then the values back to back.
// https://www.sqlite.org/fileformat.html#record_format
object Records:
  def decode(payload: Array[Byte], textEncoding: Charset): Vector[Value] =
    val header = Cursor(payload, 0)
    val headerSize = header.varint().toInt // this count includes the varint itself
    val serialTypes = Vector.newBuilder[Long]
    while header.position < headerSize do serialTypes += header.varint()

    val body = Cursor(payload, headerSize)
    serialTypes.result().map(readValue(body, _, textEncoding))

  private def readValue(body: Cursor, serialType: Long, textEncoding: Charset): Value =
    serialType match
      case 0L => null
      case 1L => body.signed(1)
      case 2L => body.signed(2)
      case 3L => body.signed(3)
      case 4L => body.signed(4)
      case 5L => body.signed(6)
      case 6L => body.signed(8)
      case 7L => java.lang.Double.longBitsToDouble(body.signed(8))
      case 8L => 0L // the constants 0 and 1 take no space in the body at all
      case 9L => 1L
      case 10L | 11L => throw new IllegalStateException(s"reserved serial type $serialType")
      // From 12 up: even numbers are blobs, odd numbers are text.
      case _ if serialType % 2 == 0 => body.take(((serialType - 12) / 2).toInt)
      case _ => new String(body.take(((serialType - 13) / 2).toInt), textEncoding)
