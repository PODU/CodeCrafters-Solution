package codecrafters_kafka

import java.io.{BufferedInputStream, BufferedOutputStream, DataInputStream, DataOutputStream, EOFException, IOException}
import java.net.{InetSocketAddress, ServerSocket, Socket}
import java.nio.file.Path
import scala.util.Using

object ApiKeys:
  val Produce: Short = 0
  val Fetch: Short = 1
  val ApiVersions: Short = 18
  val DescribeTopicPartitions: Short = 75

// Request header v2; body is whatever's left in the reader.
final case class Request(apiKey: Short, apiVersion: Short, correlationId: Int, clientId: Option[String], body: WireReader)

// One thread per connection; requests on a connection are answered in order.
final class Broker(port: Int, logDirectory: Path):
  def run(): Unit =
    Using.resource(ServerSocket()) { listener =>
      listener.setReuseAddress(true) // the tester restarts us often, so don't trip over the old socket
      listener.bind(InetSocketAddress(port))
      while true do
        val socket = listener.accept()
        val t = Thread(() => serve(socket))
        t.setDaemon(true)
        t.start()
    }

  private def serve(socket: Socket): Unit =
    try
      Using.resource(socket) { socket =>
        val in = DataInputStream(BufferedInputStream(socket.getInputStream))
        val out = DataOutputStream(BufferedOutputStream(socket.getOutputStream))
        while true do
          val message = new Array[Byte](in.readInt())
          in.readFully(message)
          val response = respond(parseHeader(message))
          out.writeInt(response.length)
          out.write(response)
          out.flush()
      }
    catch
      case _: EOFException => // client hung up between requests: the normal way out
      case e: Exception => System.err.println(s"Dropping a connection: $e")

  private def parseHeader(message: Array[Byte]): Request =
    val reader = WireReader(message)
    val apiKey = reader.int16()
    val apiVersion = reader.int16()
    val correlationId = reader.int32()
    val clientId = reader.nullableString()
    reader.skipTaggedFields()
    Request(apiKey, apiVersion, correlationId, clientId, reader)

  // Header + body, without the size prefix.
  private def respond(request: Request): Array[Byte] =
    val response = WireWriter().int32(request.correlationId)
    request.apiKey match
      // ApiVersions always uses the old response header with no tagged fields, so
      // that even a client that doesn't know which versions we speak can read it.
      case ApiKeys.ApiVersions => response.bytes(ApiVersions.respond(request))
      case ApiKeys.DescribeTopicPartitions =>
        response.emptyTaggedFields().bytes(DescribeTopicPartitions.respond(request, ClusterMetadata.load(logDirectory)))
      case ApiKeys.Fetch =>
        response.emptyTaggedFields().bytes(Fetch.respond(request, ClusterMetadata.load(logDirectory), logDirectory))
      case ApiKeys.Produce =>
        response.emptyTaggedFields().bytes(Produce.respond(request, ClusterMetadata.load(logDirectory), logDirectory))
      case other => throw IOException(s"unsupported API key $other")
    response.toByteArray
