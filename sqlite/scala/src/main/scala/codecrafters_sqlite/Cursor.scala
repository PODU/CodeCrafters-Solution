package codecrafters_sqlite

import java.util.Arrays
import scala.annotation.tailrec

final class Cursor(val data: Array[Byte], var position: Int):
  def u8(): Int =
    val b = data(position) & 0xff
    position += 1
    b

  def u16(): Int = (u8() << 8) | u8()

  def u32(): Int = (u16() << 16) | u16()

  // 1 to 8 byte big-endian signed int, as used in records.
  def signed(bytes: Int): Long =
    var value = data(position).toLong // the first byte keeps its sign
    position += 1
    for _ <- 1 until bytes do value = (value << 8) | u8()
    value

  // 1-9 bytes. The first eight carry 7 bits each with the high bit meaning
  // "more follows"; a ninth byte, if any, contributes all 8 bits.
  def varint(): Long =
    @tailrec
    def loop(value: Long, bytesRead: Int): Long =
      if bytesRead == 8 then (value << 8) | u8()
      else
        val b = u8()
        val next = (value << 7) | (b & 0x7f)
        if (b & 0x80) == 0 then next else loop(next, bytesRead + 1)
    loop(0L, 0)

  def take(length: Int): Array[Byte] =
    val bytes = Arrays.copyOfRange(data, position, position + length)
    position += length
    bytes
