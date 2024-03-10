package codecrafters_dns_server

import java.net.{DatagramPacket, DatagramSocket, InetSocketAddress, SocketTimeoutException}
import java.util.concurrent.ThreadLocalRandom
import scala.annotation.tailrec
import scala.util.Using

/**
 * Passes questions on to another DNS server. That server only answers
 * messages with a single question in them, so each question goes on its own.
 */
final class Forwarder(upstream: InetSocketAddress):
  import Forwarder.TimeoutMillis

  /** None if upstream never replied. */
  def resolve(question: Message.Question, recursionDesired: Boolean): Option[List[Message.ResourceRecord]] =
    // A fresh ID for each query, so a late reply to some earlier query can't be mistaken for this one.
    val id = ThreadLocalRandom.current().nextInt(0x10000)
    val bytes = Message(
      Message.Header(id, false, 0, false, false, recursionDesired, false, 0),
      List(question),
      Nil,
      Nil,
      Nil
    ).toBytes

    // Each query gets its own socket, so replies can't get mixed up between threads.
    Using.resource(new DatagramSocket()) { socket =>
      socket.send(new DatagramPacket(bytes, bytes.length, upstream))
      val buffer = new Array[Byte](4096)
      val deadline = System.currentTimeMillis() + TimeoutMillis

      @tailrec
      def awaitReply(): Option[List[Message.ResourceRecord]] =
        if System.currentTimeMillis() >= deadline then None
        else
          // Stray packets don't get to stretch the wait past the deadline.
          socket.setSoTimeout(math.max(1L, deadline - System.currentTimeMillis()).toInt)
          val packet = new DatagramPacket(buffer, buffer.length)
          val received =
            try
              socket.receive(packet)
              true
            catch case _: SocketTimeoutException => false
          if !received then None
          else
            val reply =
              try Some(Message.parse(packet.getData, packet.getLength))
              catch case _: IllegalArgumentException => None // garbled, so keep waiting
            reply match
              case Some(msg) if msg.header.response && msg.header.id == id => Some(msg.answers)
              case _                                                       => awaitReply()

      awaitReply()
    }

object Forwarder:
  // Clients usually give up after about two seconds, so leave time to answer them anyway.
  private val TimeoutMillis = 1000
