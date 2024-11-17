package codecrafters_bittorrent

import java.io.IOException
import java.net.InetSocketAddress
import java.nio.charset.StandardCharsets.{ISO_8859_1, UTF_8}
import java.nio.file.Path
import scala.collection.mutable
import scala.util.Using

object Main:
  // Magnet links don't tell us the file size, but trackers want a "left" value, and any non-zero one does.
  private val UnknownLength = 999L

  def main(args: Array[String]): Unit =
    if args.length < 2 then
      System.err.println("Usage: ./your_program.sh <command> [args...]")
      sys.exit(1)

    try run(args)
    catch
      case e: (IOException | IllegalArgumentException) =>
        System.err.println(s"Error: ${e.getMessage}")
        sys.exit(1)

  private def run(args: Array[String]): Unit = args(0) match
    case "decode" =>
      println(toJson(Bencode.decode(args(1).getBytes(UTF_8))))
    case "info" =>
      println(Torrent.fromFile(Path.of(args(1))).describe)
    case "peers" =>
      val torrent = Torrent.fromFile(Path.of(args(1)))
      for peer <- Tracker.peers(torrent.trackerUrl, torrent.infoHash, torrent.length) do
        println(Tracker.describe(peer))
    case "handshake" =>
      val torrent = Torrent.fromFile(Path.of(args(1)))
      Using.resource(PeerConnection.open(parsePeer(args(2)), torrent.infoHash, withExtensions = false)) { connection =>
        println(s"Peer ID: ${Torrent.hex(connection.remotePeerId)}")
      }
    case "download_piece" =>
      val torrent = Torrent.fromFile(Path.of(args(3)))
      downloaderFor(torrent, withExtensions = false).downloadPiece(args(4).toInt, Path.of(args(2)))
    case "download" =>
      val torrent = Torrent.fromFile(Path.of(args(3)))
      downloaderFor(torrent, withExtensions = false).downloadAll(Path.of(args(2)))
    case "magnet_parse" =>
      val magnet = Magnet.parse(args(1))
      println(s"Tracker URL: ${magnet.trackerUrl.orNull}")
      println(s"Info Hash: ${Torrent.hex(magnet.infoHash)}")
    case "magnet_handshake" =>
      magnetHandshake(Magnet.parse(args(1)))
    case "magnet_info" =>
      println(magnetTorrent(Magnet.parse(args(1))).describe)
    case "magnet_download_piece" =>
      val torrent = magnetTorrent(Magnet.parse(args(3)))
      downloaderFor(torrent, withExtensions = true).downloadPiece(args(4).toInt, Path.of(args(2)))
    case "magnet_download" =>
      val torrent = magnetTorrent(Magnet.parse(args(3)))
      downloaderFor(torrent, withExtensions = true).downloadAll(Path.of(args(2)))
    case other =>
      System.err.println(s"Unknown command: $other")
      sys.exit(1)

  private def downloaderFor(torrent: Torrent, withExtensions: Boolean): Downloader =
    val peers = Tracker.peers(torrent.trackerUrl, torrent.infoHash, torrent.length)
    new Downloader(torrent, peers, withExtensions)

  private def magnetHandshake(magnet: Magnet): Unit =
    withFirstWorkingPeer(magnet, "couldn't complete a handshake with any peer") { connection =>
      connection.exchangeExtensionHandshakes()
      println(s"Peer ID: ${Torrent.hex(connection.remotePeerId)}")
      connection.remoteMetadataExtensionId.foreach(id => println(s"Peer Metadata Extension ID: $id"))
    }

  /** Turns a magnet link into a full torrent by asking peers for the info dictionary, one peer at a time. */
  private def magnetTorrent(magnet: Magnet): Torrent =
    val tracker = trackerOf(magnet)
    withFirstWorkingPeer(magnet, "no peer would give us the torrent's metadata") { connection =>
      connection.exchangeExtensionHandshakes()
      Torrent.fromInfo(tracker, connection.fetchMetadata(magnet.infoHash), magnet.infoHash)
    }

  private def withFirstWorkingPeer[A](magnet: Magnet, failure: String)(attempt: PeerConnection => A): A =
    val peers = Tracker.peers(trackerOf(magnet), magnet.infoHash, UnknownLength)
    val results = peers.iterator.map { peer =>
      try Some(Using.resource(PeerConnection.open(peer, magnet.infoHash, withExtensions = true))(attempt))
      catch
        case e: IOException =>
          System.err.println(s"Skipping peer ${Tracker.describe(peer)}: ${e.getMessage}")
          None
    }
    results.collectFirst { case Some(result) => result }.getOrElse(throw new IOException(failure))

  private def trackerOf(magnet: Magnet): String =
    magnet.trackerUrl.getOrElse(throw new IllegalArgumentException("magnet link has no tr= tracker"))

  private def parsePeer(text: String): InetSocketAddress =
    val colon = text.lastIndexOf(':')
    new InetSocketAddress(text.substring(0, colon), text.substring(colon + 1).toInt)

  // decode's JSON mimics Gson with HTML escaping off.

  private def toJson(value: BValue): String = value match
    case BValue.BString(bytes) => quote(new String(bytes, UTF_8))
    case BValue.BInt(number)   => number.toString
    case BValue.BList(items)   => items.map(toJson).mkString("[", ",", "]")
    case BValue.BDict(entries) =>
      // Keys were kept as Latin-1 to preserve their bytes. Read those bytes as UTF-8 for display.
      val converted = mutable.LinkedHashMap.empty[String, String]
      for (key, item) <- entries do converted(new String(key.getBytes(ISO_8859_1), UTF_8)) = toJson(item)
      converted.iterator.map((key, json) => s"${quote(key)}:$json").mkString("{", ",", "}")

  private def quote(text: String): String =
    val out = new StringBuilder("\"")
    for c <- text do
      c match
        case '"'      => out ++= "\\\""
        case '\\'     => out ++= "\\\\"
        case '\t'     => out ++= "\\t"
        case '\b'     => out ++= "\\b"
        case '\n'     => out ++= "\\n"
        case '\r'     => out ++= "\\r"
        case '\f'     => out ++= "\\f"
        // Control characters, plus the two line separators JavaScript chokes on.
        case _ if c < ' ' || c == 0x2028 || c == 0x2029 => out ++= "\\u%04x".format(c.toInt)
        case _ => out += c
    out += '"'
    out.toString
