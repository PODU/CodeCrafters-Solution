package codecrafters_dns_server

import java.io.IOException
import java.net.InetSocketAddress

object Main:
  private val DefaultPort = 2053

  /** ./your_program.sh [--resolver <ip>:<port>] */
  def main(args: Array[String]): Unit =
    val forwarder = parseArgs(args.toList)
    // PORT is only for running several servers side by side locally. The tester uses 2053.
    val port = sys.env.get("PORT").map(_.toInt).getOrElse(DefaultPort)
    try Server(forwarder).serve(port)
    catch
      case e: IOException =>
        System.err.println(s"Server stopped: ${e.getMessage}")
        sys.exit(1)

  // If --resolver shows up more than once, the last one wins.
  private def parseArgs(args: List[String]): Option[Forwarder] = args match
    case Nil => None
    case "--resolver" :: address :: rest =>
      val forwarder = Forwarder(parseAddress(address)) // parsed before the rest, as they come
      parseArgs(rest).orElse(Some(forwarder))
    case _ =>
      System.err.println("usage: ./your_program.sh [--resolver <ip>:<port>]")
      sys.exit(1)

  /** "1.2.3.4:53". The port is split off at the last colon. */
  private def parseAddress(address: String): InetSocketAddress =
    val colon = address.lastIndexOf(':')
    if colon < 0 then new InetSocketAddress(address, 53)
    else new InetSocketAddress(address.substring(0, colon), Integer.parseInt(address.substring(colon + 1)))
