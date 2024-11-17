package codecrafters_bittorrent

import java.io.IOException
import java.net.{InetAddress, InetSocketAddress, URI}
import java.net.http.{HttpClient, HttpRequest, HttpResponse}
import java.nio.charset.StandardCharsets.UTF_8
import java.time.Duration

object Tracker:
  def peers(trackerUrl: String, infoHash: Array[Byte], bytesLeft: Long): Vector[InetSocketAddress] =
    val query = s"info_hash=${percentEncode(infoHash)}" +
      s"&peer_id=${PeerConnection.OurPeerIdText}" +
      "&port=6881&uploaded=0&downloaded=0" +
      s"&left=$bytesLeft" +
      "&compact=1"
    val uri = URI.create(trackerUrl + (if trackerUrl.contains("?") then "&" else "?") + query)

    val client = HttpClient.newBuilder()
      .followRedirects(HttpClient.Redirect.NORMAL)
      .connectTimeout(Duration.ofSeconds(10))
      .build()
    val request = HttpRequest.newBuilder(uri).timeout(Duration.ofSeconds(20)).GET().build()
    val response = client.send(request, HttpResponse.BodyHandlers.ofByteArray())
    if response.statusCode() != 200 then
      throw new IOException(s"tracker answered with HTTP ${response.statusCode()}")

    val reply = Bencode.decode(response.body())
    reply.asDict.get("failure reason") match
      case Some(BValue.BString(reason)) => throw new IOException(s"tracker refused: ${new String(reason, UTF_8)}")
      case _                            => ()
    decodeCompactPeers(reply.field("peers").asBytes)

  /** Compact format: 6 bytes per peer, a 4-byte IPv4 address then a 2-byte big-endian port. */
  private def decodeCompactPeers(compact: Array[Byte]): Vector[InetSocketAddress] =
    compact.grouped(6).filter(_.length == 6).map { entry =>
      val port = ((entry(4) & 0xff) << 8) | (entry(5) & 0xff)
      new InetSocketAddress(InetAddress.getByAddress(entry.take(4)), port)
    }.toVector

  /** URL-encodes raw bytes. The info hash is binary, so URLEncoder (which wants text) won't do. */
  private def percentEncode(bytes: Array[Byte]): String =
    val sb = new StringBuilder
    for b <- bytes do
      val c = (b & 0xff).toChar
      val unreserved = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') ||
        c == '-' || c == '_' || c == '.' || c == '~'
      if unreserved then sb += c
      else sb ++= "%%%02X".format(b & 0xff)
    sb.toString

  def describe(peer: InetSocketAddress): String =
    s"${peer.getAddress.getHostAddress}:${peer.getPort}"
