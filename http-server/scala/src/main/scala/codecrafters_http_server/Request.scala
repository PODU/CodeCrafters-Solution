package codecrafters_http_server

import java.io.{ByteArrayOutputStream, InputStream}
import java.nio.charset.StandardCharsets
import java.util.Locale
import scala.annotation.tailrec
import scala.collection.mutable

/** One parsed HTTP/1.x request. Header names are stored in lower case, since they're case-insensitive. */
final case class Request(
    method: String,
    target: String,
    version: String,
    headers: Map[String, String],
    body: Array[Byte]
):
  def header(name: String): Option[String] = headers.get(name.toLowerCase(Locale.ROOT))

  def path: String =
    val question = target.indexOf('?')
    if question < 0 then target else target.substring(0, question)

  // HTTP/1.1 stays open unless told "close"; HTTP/1.0 closes unless told "keep-alive".
  def keepAlive: Boolean =
    val tokens = header("Connection").fold("")(_.toLowerCase(Locale.ROOT))
    if version == "HTTP/1.0" then tokens.contains("keep-alive")
    else !tokens.contains("close")

object Request:
  /** status is what to answer with, usually 400. */
  final class BadRequest(val status: Int, message: String) extends Exception(message)

  private val MaxLine = 8 * 1024
  private val MaxHeaders = 100
  private val MaxBody = 16 * 1024 * 1024

  /** None if the client closed the connection cleanly between requests. */
  def read(in: InputStream): Option[Request] =
    var requestLine = readLine(in)
    // Some clients send stray blank lines between requests, and RFC 9112 says to skip them.
    while requestLine.contains("") do requestLine = readLine(in)
    requestLine.map(parse(in, _))

  private def parse(in: InputStream, requestLine: String): Request =
    val parts = requestLine.split(" ")
    if parts.length != 3 || parts(0).isEmpty || parts(1).isEmpty then
      throw BadRequest(400, s"bad request line: $requestLine")
    val version = parts(2)
    if version != "HTTP/1.1" && version != "HTTP/1.0" then
      throw BadRequest(505, s"unsupported version $version")

    def nextHeaderLine(): String =
      readLine(in).getOrElse(throw BadRequest(400, "connection closed in the middle of the headers"))

    val headers = mutable.LinkedHashMap.empty[String, String]
    var line = nextHeaderLine()
    while line.nonEmpty do // a blank line ends the headers
      if headers.size >= MaxHeaders then throw BadRequest(431, "too many headers")
      val colon = line.indexOf(':')
      if colon <= 0 then throw BadRequest(400, s"bad header line: $line")
      val name = line.substring(0, colon).strip().toLowerCase(Locale.ROOT)
      val value = line.substring(colon + 1).strip()
      // A repeated header is the same as one header with the values joined by commas.
      headers.updateWith(name)(previous => Some(previous.fold(value)(first => s"$first, $value")))
      line = nextHeaderLine()

    val body = readBody(in, headers)
    Request(parts(0), parts(1), version, headers.toMap, body)

  private def readBody(in: InputStream, headers: mutable.Map[String, String]): Array[Byte] =
    headers.get("transfer-encoding") match
      case Some(transferEncoding) =>
        if !transferEncoding.equalsIgnoreCase("chunked") then
          throw BadRequest(501, s"unsupported transfer encoding $transferEncoding")
        readChunked(in)
      case None =>
        headers.get("content-length") match
          case None                => Array.emptyByteArray
          case Some(contentLength) => readFixedLength(in, contentLength)

  private def readFixedLength(in: InputStream, contentLength: String): Array[Byte] =
    val length =
      try java.lang.Long.parseLong(contentLength)
      catch case _: NumberFormatException => throw BadRequest(400, s"bad Content-Length: $contentLength")
    if length < 0 then throw BadRequest(400, s"bad Content-Length: $contentLength")
    if length > MaxBody then throw BadRequest(413, "body too big")
    val body = in.readNBytes(length.toInt)
    if body.length < length then throw BadRequest(400, "connection closed before the whole body arrived")
    body

  /** Chunked bodies are a series of "<size in hex>\r\n<data>\r\n", ending with a chunk of size 0. */
  private def readChunked(in: InputStream): Array[Byte] =
    val body = new ByteArrayOutputStream()

    @tailrec
    def readChunks(): Unit =
      val sizeLine =
        readLine(in).getOrElse(throw BadRequest(400, "connection closed in the middle of a chunked body"))
      val semicolon = sizeLine.indexOf(';') // chunk extensions can follow the size; they're ignored
      val hex = (if semicolon < 0 then sizeLine else sizeLine.substring(0, semicolon)).strip()
      val size =
        try Integer.parseInt(hex, 16)
        catch case _: NumberFormatException => throw BadRequest(400, s"bad chunk size: $sizeLine")
      if size < 0 || body.size + size.toLong > MaxBody then throw BadRequest(413, "body too big")
      if size > 0 then
        val chunk = in.readNBytes(size)
        if chunk.length < size then throw BadRequest(400, "connection closed in the middle of a chunk")
        body.writeBytes(chunk)
        readLine(in) // the CRLF after each chunk's data
        readChunks()

    readChunks()
    // Optional trailer headers follow the last chunk, up to a blank line.
    while readLine(in).exists(_.nonEmpty) do ()
    body.toByteArray

  // Strips the line ending. CRLF is expected but a bare LF is tolerated.
  // None means EOF before any byte of the line.
  private def readLine(in: InputStream): Option[String] =
    val line = new ByteArrayOutputStream()
    var b = in.read()
    while b != '\n' do
      if b < 0 then
        if line.size == 0 then return None
        throw BadRequest(400, "connection closed in the middle of a line")
      line.write(b)
      if line.size > MaxLine then throw BadRequest(431, "line too long")
      b = in.read()
    val bytes = line.toByteArray
    val length = if bytes.nonEmpty && bytes.last == '\r'.toByte then bytes.length - 1 else bytes.length
    Some(new String(bytes, 0, length, StandardCharsets.ISO_8859_1))
