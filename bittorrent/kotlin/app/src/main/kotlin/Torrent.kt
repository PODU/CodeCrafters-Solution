import java.nio.file.Files
import java.nio.file.Path
import java.security.MessageDigest
import java.util.HexFormat

/** What we need to know about a single-file torrent, whether it came from a .torrent file or a magnet link. */
class Torrent(
    val trackerUrl: String,
    val infoHash: ByteArray,
    val length: Long,
    val pieceLength: Int,
    val pieceHashes: List<ByteArray>,
) {
    /** Every piece is pieceLength long except the last, which gets whatever is left over. */
    fun sizeOfPiece(index: Int): Int = minOf(pieceLength.toLong(), length - index.toLong() * pieceLength).toInt()

    fun describe(): String = (
        listOf(
            "Tracker URL: $trackerUrl",
            "Length: $length",
            "Info Hash: ${hex(infoHash)}",
            "Piece Length: $pieceLength",
            "Piece Hashes:",
        ) + pieceHashes.map { hex(it) }
        ).joinToString("\n")

    companion object {
        fun fromFile(file: Path): Torrent {
            val metainfo = dictionary(Bencode.decode(Files.readAllBytes(file)))
            val announce = String(metainfo["announce"] as ByteArray, Charsets.UTF_8)
            val info = dictionary(metainfo["info"])
            // The info hash is the SHA-1 of the info dictionary exactly as bencoded.
            return fromInfo(announce, info, sha1(Bencode.encode(info)))
        }

        /** For magnet links, where the info dictionary arrives from a peer instead of a file. */
        fun fromInfo(trackerUrl: String, info: Map<String, Any>, infoHash: ByteArray): Torrent {
            val pieces = info["pieces"] as ByteArray
            val hashes = (0 until pieces.size / 20).map { pieces.copyOfRange(it * 20, it * 20 + 20) }
            val length = info["length"] as Long
            val pieceLength = (info["piece length"] as Long).toInt()
            return Torrent(trackerUrl, infoHash, length, pieceLength, hashes)
        }

        @Suppress("UNCHECKED_CAST")
        fun dictionary(value: Any?): Map<String, Any> = value as Map<String, Any>

        fun sha1(data: ByteArray): ByteArray = MessageDigest.getInstance("SHA-1").digest(data)

        fun hex(bytes: ByteArray): String = HexFormat.of().formatHex(bytes)
    }
}
