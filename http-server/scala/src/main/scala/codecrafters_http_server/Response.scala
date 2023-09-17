package codecrafters_http_server

import java.io.{ByteArrayOutputStream, OutputStream}
import java.nio.charset.StandardCharsets
import java.util.zip.GZIPOutputStream
import scala.collection.mutable
import scala.util.Using

final class Response(val status: Int):
  private val headers = mutable.LinkedHashMap.empty[String, String]
  private var content = Array.emptyByteArray

  def header(name: String, value: String): Response =
    headers(name) = value
    this

  def body(contentType: String, bytes: Array[Byte]): Response =
    headers("Content-Type") = contentType
    content = bytes
    this

  // Content-Length is added at write time, so it ends up as the compressed size.
  def gzip(): Response =
    val compressed = new ByteArrayOutputStream()
    Using.resource(new GZIPOutputStream(compressed))(_.write(content))
    content = compressed.toByteArray
    headers("Content-Encoding") = "gzip"
    this

  def hasBody: Boolean = content.nonEmpty

  // For HEAD: same headers as GET, no body.
  def writeTo(out: OutputStream, includeBody: Boolean): Unit =
    val head = new StringBuilder()
    head ++= s"HTTP/1.1 $status ${Response.Reasons.getOrElse(status, "Unknown")}\r\n"
    for (name, value) <- headers do head ++= s"$name: $value\r\n"
    // Content-Length is always sent, even when it's 0. Without it, a client on a
    // kept-alive connection can't tell where this response ends and the next begins.
    head ++= s"Content-Length: ${content.length}\r\n"
    head ++= "\r\n"
    out.write(head.toString.getBytes(StandardCharsets.ISO_8859_1))
    if includeBody then out.write(content)
    out.flush()

object Response:
  private val Reasons = Map(
    200 -> "OK",
    201 -> "Created",
    400 -> "Bad Request",
    403 -> "Forbidden",
    404 -> "Not Found",
    405 -> "Method Not Allowed",
    413 -> "Content Too Large",
    431 -> "Request Header Fields Too Large",
    500 -> "Internal Server Error",
    501 -> "Not Implemented",
    505 -> "HTTP Version Not Supported"
  )

  /**
   * text comes from the request, which is read as ISO-8859-1 (one char per byte), so
   * encoding it the same way sends back exactly the bytes the client sent.
   */
  def text(text: String): Response =
    Response(200).body("text/plain", text.getBytes(StandardCharsets.ISO_8859_1))
