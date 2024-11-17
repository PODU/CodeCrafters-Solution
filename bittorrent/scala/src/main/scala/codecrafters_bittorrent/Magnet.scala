package codecrafters_bittorrent

import java.net.URLDecoder
import java.nio.charset.StandardCharsets.UTF_8
import java.util.HexFormat

/** A magnet link: magnet:?xt=urn:btih:<hex info hash>&dn=<name>&tr=<tracker url> */
final case class Magnet(infoHash: Array[Byte], name: Option[String], trackerUrl: Option[String])

object Magnet:
  private val Prefix = "magnet:?"
  private val HashPrefix = "urn:btih:"

  def parse(link: String): Magnet =
    if !link.startsWith(Prefix) then throw new IllegalArgumentException(s"not a magnet link: $link")

    var infoHash: Option[Array[Byte]] = None
    var name: Option[String] = None
    var tracker: Option[String] = None
    for parameter <- link.substring(Prefix.length).split("&") do
      val equals = parameter.indexOf('=')
      if equals >= 0 then
        val key = parameter.substring(0, equals)
        val value = URLDecoder.decode(parameter.substring(equals + 1), UTF_8)
        key match
          case "xt" if value.startsWith(HashPrefix) =>
            infoHash = Some(HexFormat.of().parseHex(value.substring(HashPrefix.length)))
          case "dn"                     => name = Some(value)
          case "tr" if tracker.isEmpty => tracker = Some(value) // we only use the first tracker
          case _                        => ()

    val hash = infoHash.getOrElse(throw new IllegalArgumentException("magnet link has no xt=urn:btih: info hash"))
    Magnet(hash, name, tracker)
