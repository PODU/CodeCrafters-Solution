package codecrafters_bittorrent

import java.nio.charset.StandardCharsets.UTF_8
import java.nio.file.{Files, Path}
import java.security.MessageDigest
import java.util.HexFormat

/** What we need to know about a single-file torrent, whether it came from a .torrent file or a magnet link. */
final case class Torrent(
    trackerUrl: String,
    infoHash: Array[Byte],
    length: Long,
    pieceLength: Int,
    pieceHashes: Vector[Array[Byte]]
):
  /** Every piece is pieceLength long except the last, which gets whatever is left over. */
  def sizeOfPiece(index: Int): Int =
    math.min(pieceLength.toLong, length - index.toLong * pieceLength).toInt

  def describe: String =
    val lines = Vector(
      s"Tracker URL: $trackerUrl",
      s"Length: $length",
      s"Info Hash: ${Torrent.hex(infoHash)}",
      s"Piece Length: $pieceLength",
      "Piece Hashes:"
    ) ++ pieceHashes.map(Torrent.hex)
    lines.mkString("\n")

object Torrent:
  def fromFile(file: Path): Torrent =
    val metainfo = Bencode.decode(Files.readAllBytes(file))
    val announce = new String(metainfo.field("announce").asBytes, UTF_8)
    val info = metainfo.field("info")
    // The info hash is the SHA-1 of the info dictionary exactly as bencoded.
    fromInfo(announce, info, sha1(Bencode.encode(info)))

  /** For magnet links, where the info dictionary arrives from a peer instead of a file. */
  def fromInfo(trackerUrl: String, info: BValue, infoHash: Array[Byte]): Torrent =
    val hashes = info.field("pieces").asBytes.grouped(20).toVector
    val length = info.field("length").asLong
    val pieceLength = info.field("piece length").asLong.toInt
    Torrent(trackerUrl, infoHash, length, pieceLength, hashes)

  def sha1(data: Array[Byte]): Array[Byte] = MessageDigest.getInstance("SHA-1").digest(data)

  def hex(bytes: Array[Byte]): String = HexFormat.of().formatHex(bytes)
