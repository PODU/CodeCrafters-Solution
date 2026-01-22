import java.io.IOException
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.URI
import java.net.http.HttpClient
import java.net.http.HttpRequest
import java.net.http.HttpResponse
import java.time.Duration

/** Asks an HTTP tracker which peers have the torrent. */
object Tracker {
    fun peers(trackerUrl: String?, infoHash: ByteArray, bytesLeft: Long): List<InetSocketAddress> {
        requireNotNull(trackerUrl) { "no tracker URL to ask for peers" }
        val query = "info_hash=${percentEncode(infoHash)}" +
            "&peer_id=${PeerConnection.OUR_PEER_ID_TEXT}" +
            "&port=6881&uploaded=0&downloaded=0" +
            "&left=$bytesLeft" +
            "&compact=1"
        val uri = URI.create(trackerUrl + (if ('?' in trackerUrl) "&" else "?") + query)

        val client = HttpClient.newBuilder()
            .followRedirects(HttpClient.Redirect.NORMAL)
            .connectTimeout(Duration.ofSeconds(10))
            .build()
        val response = client.send(
            HttpRequest.newBuilder(uri).timeout(Duration.ofSeconds(20)).GET().build(),
            HttpResponse.BodyHandlers.ofByteArray(),
        )
        if (response.statusCode() != 200) throw IOException("tracker answered with HTTP ${response.statusCode()}")

        val answer = Torrent.dictionary(Bencode.decode(response.body()))
        (answer["failure reason"] as? ByteArray)?.let {
            throw IOException("tracker refused: ${String(it, Charsets.UTF_8)}")
        }
        return decodeCompactPeers(answer["peers"] as ByteArray)
    }

    /** Compact format: 6 bytes per peer, a 4-byte IPv4 address then a 2-byte big-endian port. */
    private fun decodeCompactPeers(compact: ByteArray): List<InetSocketAddress> =
        (0 until compact.size / 6).map { peer ->
            val i = peer * 6
            val address = InetAddress.getByAddress(compact.copyOfRange(i, i + 4))
            val port = ((compact[i + 4].toInt() and 0xFF) shl 8) or (compact[i + 5].toInt() and 0xFF)
            InetSocketAddress(address, port)
        }

    /** URL-encodes raw bytes. The info hash is binary, so URLEncoder (which wants text) won't do. */
    private fun percentEncode(bytes: ByteArray): String = buildString {
        for (b in bytes) {
            val c = (b.toInt() and 0xFF).toChar()
            if (c in 'a'..'z' || c in 'A'..'Z' || c in '0'..'9' || c in "-_.~") {
                append(c)
            } else {
                append('%').append("%02X".format(b.toInt() and 0xFF))
            }
        }
    }

    fun describe(peer: InetSocketAddress): String = "${peer.address.hostAddress}:${peer.port}"
}
