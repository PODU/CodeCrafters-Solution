package codecrafters_dns_server

import java.io.IOException
import java.net.{DatagramPacket, DatagramSocket, SocketAddress}
import java.util.concurrent.{Callable, ExecutionException, Executors}
import scala.util.Using

final class Server(forwarder: Option[Forwarder]): // None means answer everything ourselves
  import Server.*

  // Shared by requests and their questions. A cached pool grows as needed, so a
  // request blocked on its questions can't starve them. Platform threads, not
  // virtual ones, so we don't need Java 21.
  private val pool = Executors.newCachedThreadPool()

  def serve(port: Int): Unit =
    Using.resource(new DatagramSocket(port)) { socket =>
      println(s"Listening on UDP port $port")
      while true do
        val buffer = new Array[Byte](4096)
        val packet = new DatagramPacket(buffer, buffer.length)
        socket.receive(packet)
        val request = packet.getData.take(packet.getLength)
        val client = packet.getSocketAddress
        // Forwarding can take a while, so don't make other clients wait behind it.
        pool.execute(() => respond(socket, request, client))
    }

  private def respond(socket: DatagramSocket, request: Array[Byte], client: SocketAddress): Unit =
    try
      for reply <- answer(request) do socket.send(new DatagramPacket(reply, reply.length, client))
    catch
      case e: IOException => System.err.println(s"Couldn't answer $client: ${e.getMessage}")

  /** None when the request is too broken to reply to. Throws IOException if resolving fails. */
  def answer(request: Array[Byte]): Option[Array[Byte]] =
    val parsed =
      try Right(Message.parse(request, request.length))
      catch case _: IllegalArgumentException => Left(())
    parsed match
      case Left(()) =>
        // We can still say "format error", as long as there's an ID to reply to.
        if request.length < 2 then None
        else
          val id = ((request(0) & 0xff) << 8) | (request(1) & 0xff)
          Some(reply(id, 0, recursionDesired = false, FormatError, Nil, Nil))

      case Right(query) if query.header.response =>
        None // someone sent us a reply; answering it could start an endless back-and-forth

      case Right(query) if query.header.opcode != 0 =>
        val header = query.header
        Some(reply(header.id, header.opcode, header.recursionDesired, NotImplemented, query.questions, Nil))

      case Right(query) =>
        val header = query.header
        // Ask about every question at once, so that several questions take no
        // longer than one. The answers still go out in question order.
        val pending = query.questions.map { question =>
          pool.submit((() => answersFor(question, header.recursionDesired)): Callable[List[Message.ResourceRecord]])
        }
        val answers =
          try pending.flatMap(_.get())
          catch
            case e @ (_: InterruptedException | _: ExecutionException) =>
              throw IOException("couldn't resolve a question", e)
        Some(reply(header.id, 0, header.recursionDesired, 0, query.questions, answers))

  private def answersFor(question: Message.Question, recursionDesired: Boolean): List[Message.ResourceRecord] =
    forwarder.flatMap(_.resolve(question, recursionDesired)).filter(_.nonEmpty).getOrElse {
      // Nobody to ask, or they didn't know: answer A questions with a fixed address.
      if question.qtype == Message.TypeA && question.qclass == Message.ClassIN then
        List(Message.ResourceRecord(question.name, Message.TypeA, Message.ClassIN, PlaceholderTtl, PlaceholderAddress))
      else Nil
    }

object Server:
  // Handed out when there's no upstream, or it had nothing for us.
  private val PlaceholderAddress = Array[Byte](8, 8, 8, 8)
  private val PlaceholderTtl = 60L
  private val NotImplemented = 4
  private val FormatError = 1

  private def reply(
      id: Int,
      opcode: Int,
      recursionDesired: Boolean,
      responseCode: Int,
      questions: List[Message.Question],
      answers: List[Message.ResourceRecord]
  ): Array[Byte] =
    val header = Message.Header(id, true, opcode, false, false, recursionDesired, false, responseCode)
    Message(header, questions, answers, Nil, Nil).toBytes
