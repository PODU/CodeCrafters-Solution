package codecrafters_dns_server

import java.io.ByteArrayOutputStream
import java.nio.charset.StandardCharsets
import scala.annotation.tailrec

/**
 * A DNS message: a 12-byte header, then the question, answer, authority and
 * additional sections. The wire format is in RFC 1035, section 4.1.
 */
final case class Message(
    header: Message.Header,
    questions: List[Message.Question],
    answers: List[Message.ResourceRecord],
    authorities: List[Message.ResourceRecord],
    additionals: List[Message.ResourceRecord]
):
  import Message.{writeName, writeU16}

  // No name compression on the way out; the tester doesn't need it.
  def toBytes: Array[Byte] =
    val out = new ByteArrayOutputStream(512)
    writeU16(out, header.id)
    val flags = (if header.response then 0x8000 else 0)
      | (header.opcode & 0xf) << 11
      | (if header.authoritative then 0x0400 else 0)
      | (if header.truncated then 0x0200 else 0)
      | (if header.recursionDesired then 0x0100 else 0)
      | (if header.recursionAvailable then 0x0080 else 0)
      | (header.responseCode & 0xf)
    writeU16(out, flags)
    writeU16(out, questions.size)
    writeU16(out, answers.size)
    writeU16(out, authorities.size)
    writeU16(out, additionals.size)

    for question <- questions do
      writeName(out, question.name)
      writeU16(out, question.qtype)
      writeU16(out, question.qclass)
    for record <- answers ++ authorities ++ additionals do
      writeName(out, record.name)
      writeU16(out, record.rtype)
      writeU16(out, record.rclass)
      writeU16(out, (record.ttl >>> 16).toInt)
      writeU16(out, record.ttl.toInt)
      writeU16(out, record.data.length)
      out.writeBytes(record.data)
    out.toByteArray

object Message:
  val TypeA = 1
  val ClassIN = 1

  /** Only the flags. The section counts come from the lists when the message is written. */
  final case class Header(
      id: Int,
      response: Boolean,
      opcode: Int,
      authoritative: Boolean,
      truncated: Boolean,
      recursionDesired: Boolean,
      recursionAvailable: Boolean,
      responseCode: Int
  )

  final case class Question(name: String, qtype: Int, qclass: Int)

  // data stays raw: for an A record it's just the four address bytes.
  final case class ResourceRecord(name: String, rtype: Int, rclass: Int, ttl: Long, data: Array[Byte])

  /** Throws IllegalArgumentException if the packet isn't a well-formed message. */
  def parse(packet: Array[Byte], length: Int): Message =
    val in = Reader(packet, length)
    val id = in.u16()
    val flags = in.u16()
    val header = Header(
      id,
      (flags & 0x8000) != 0,
      (flags >> 11) & 0xf,
      (flags & 0x0400) != 0,
      (flags & 0x0200) != 0,
      (flags & 0x0100) != 0,
      (flags & 0x0080) != 0,
      flags & 0xf
    )
    val questionCount = in.u16()
    val answerCount = in.u16()
    val authorityCount = in.u16()
    val additionalCount = in.u16()

    val questions = List.fill(questionCount)(Question(in.name(), in.u16(), in.u16()))
    Message(header, questions, in.records(answerCount), in.records(authorityCount), in.records(additionalCount))

  private final class Reader(packet: Array[Byte], length: Int):
    private var position = 0

    def u8(): Int =
      if position >= length then throw IllegalArgumentException("message ends early")
      val b = packet(position) & 0xff
      position += 1
      b

    def u16(): Int = (u8() << 8) | u8()

    def u32(): Long = (u16().toLong << 16) | u16()

    def records(count: Int): List[ResourceRecord] =
      List.fill(count) {
        val name = this.name()
        val rtype = u16()
        val rclass = u16()
        val ttl = u32()
        val dataLength = u16()
        if position + dataLength > length then
          throw IllegalArgumentException("record data runs past the end of the message")
        val data = packet.slice(position, position + dataLength)
        position += dataLength
        ResourceRecord(name, rtype, rclass, ttl, data)
      }

    /**
     * A name is a run of labels, each a length byte and that many characters,
     * ending with a zero length. To save space, a name can instead end with a
     * pointer: two bytes starting with binary 11, whose other 14 bits give
     * the offset of the rest of the name earlier in the message.
     */
    def name(): String =
      val name = new StringBuilder()

      @tailrec
      def follow(cursor: Int, jumped: Boolean, jumps: Int): String =
        if cursor >= length then throw IllegalArgumentException("name runs past the end of the message")
        val labelLength = packet(cursor) & 0xff
        if (labelLength & 0xc0) == 0xc0 then
          if cursor + 1 >= length then throw IllegalArgumentException("name runs past the end of the message")
          if jumps + 1 > 64 then throw IllegalArgumentException("compression pointers go round in a loop")
          val target = ((labelLength & 0x3f) << 8) | (packet(cursor + 1) & 0xff)
          // Reading carries on after the pointer, not after where it points.
          if !jumped then position = cursor + 2
          follow(target, jumped = true, jumps + 1)
        else if labelLength == 0 then
          if !jumped then position = cursor + 1
          name.toString
        else
          if cursor + 1 + labelLength > length then
            throw IllegalArgumentException("label runs past the end of the message")
          if name.nonEmpty then name += '.'
          name ++= new String(packet, cursor + 1, labelLength, StandardCharsets.ISO_8859_1)
          follow(cursor + 1 + labelLength, jumped, jumps)

      follow(position, jumped = false, jumps = 0)

  private def writeU16(out: ByteArrayOutputStream, value: Int): Unit =
    out.write(value >> 8)
    out.write(value)

  private def writeName(out: ByteArrayOutputStream, name: String): Unit =
    if name.nonEmpty then
      for label <- name.split("\\.") do
        val bytes = label.getBytes(StandardCharsets.ISO_8859_1)
        if bytes.isEmpty || bytes.length > 63 then throw IllegalArgumentException(s"bad label in $name")
        out.write(bytes.length)
        out.writeBytes(bytes)
    out.write(0) // the root: an empty label ends every name
