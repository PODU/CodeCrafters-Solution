import java.io.BufferedInputStream
import java.io.BufferedOutputStream
import java.io.Closeable
import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.IOException
import java.net.InetSocketAddress
import java.net.Socket
import java.nio.ByteBuffer
import java.security.SecureRandom

/** One TCP connection to one peer, speaking the BitTorrent peer protocol (BEP 3) and the extension protocol (BEP 10). */
class PeerConnection private constructor(private val socket: Socket) : Closeable {
    class Message(val id: Int, val payload: ByteArray)

    private val input = DataInputStream(BufferedInputStream(socket.getInputStream()))
    private val output = DataOutputStream(BufferedOutputStream(socket.getOutputStream()))

    lateinit var remotePeerId: ByteArray
        private set
    private var remoteSupportsExtensions = false

    /** The peer's ID for ut_metadata, or null if it doesn't support it. */
    var remoteMetadataExtensionId: Int? = null
        private set
    private var sawBitfield = false
    private var choked = true
    private var sentInterested = false

    private fun handshake(infoHash: ByteArray, withExtensions: Boolean) {
        val reserved = ByteArray(8)
        if (withExtensions) {
            reserved[5] = 0x10 // bit 20 from the right says "I support the extension protocol"
        }
        output.writeByte(PROTOCOL.size)
        output.write(PROTOCOL)
        output.write(reserved)
        output.write(infoHash)
        output.write(OUR_PEER_ID)
        output.flush()

        val protocolLength = input.readUnsignedByte()
        val protocol = input.readNBytes(protocolLength)
        val theirReserved = input.readNBytes(8)
        val theirInfoHash = input.readNBytes(20)
        remotePeerId = input.readNBytes(20)
        if (!protocol.contentEquals(PROTOCOL) || theirReserved.size != 8 || remotePeerId.size != 20) {
            throw IOException("peer didn't answer with a BitTorrent handshake")
        }
        if (!theirInfoHash.contentEquals(infoHash)) throw IOException("peer is serving a different torrent")
        remoteSupportsExtensions = (theirReserved[5].toInt() and 0x10) != 0
    }

    /**
     * Waits for the peer's bitfield, then trades extension handshakes if the
     * peer supports them. Afterwards we know which ID it wants for ut_metadata.
     */
    fun exchangeExtensionHandshakes() {
        while (!sawBitfield) nextMessage()
        if (!remoteSupportsExtensions) return
        val dictionary = Bencode.encode(mapOf("m" to mapOf("ut_metadata" to OUR_METADATA_EXTENSION_ID.toLong())))
        send(EXTENDED, byteArrayOf(0) + dictionary)
        while (remoteMetadataExtensionId == null) nextMessage()
    }

    /** Asks for the torrent's info dictionary over ut_metadata (BEP 9), and checks it against the info hash. */
    fun fetchMetadata(infoHash: ByteArray): Map<String, Any> {
        val extensionId = remoteMetadataExtensionId ?: throw IOException("peer doesn't support the metadata extension")
        val request = Bencode.encode(mapOf("msg_type" to 0L, "piece" to 0L))
        send(EXTENDED, byteArrayOf(extensionId.toByte()) + request)

        while (true) {
            val message = nextMessage()
            if (message.id != EXTENDED || message.payload.isEmpty() ||
                (message.payload[0].toInt() and 0xFF) != OUR_METADATA_EXTENSION_ID
            ) {
                continue
            }
            // The payload is a bencoded header, and the metadata itself follows straight after it.
            val body = message.payload.copyOfRange(1, message.payload.size)
            val (headerValue, headerEnd) = Bencode.decodePrefix(body)
            val header = Torrent.dictionary(headerValue)
            if (header["msg_type"] != 1L) throw IOException("peer rejected our metadata request")
            val metadata = body.copyOfRange(headerEnd, body.size)
            if (!Torrent.sha1(metadata).contentEquals(infoHash)) {
                throw IOException("metadata from peer doesn't match the info hash")
            }
            return Torrent.dictionary(Bencode.decode(metadata))
        }
    }

    /** Downloads one piece in 16 KiB blocks, keeping a few requests in flight, and checks its hash. */
    fun downloadPiece(index: Int, size: Int, expectedHash: ByteArray): ByteArray {
        if (!sentInterested) {
            send(INTERESTED, ByteArray(0))
            sentInterested = true
        }
        while (choked) nextMessage()

        val piece = ByteArray(size)
        val blockCount = (size + BLOCK_SIZE - 1) / BLOCK_SIZE
        var requested = 0
        var received = 0
        while (received < blockCount) {
            // Asking for one block at a time means a round trip per block. A few at once keeps the pipe full.
            while (requested < blockCount && requested - received < MAX_PENDING_REQUESTS) {
                val begin = requested * BLOCK_SIZE
                send(
                    REQUEST,
                    ByteBuffer.allocate(12).putInt(index).putInt(begin).putInt(minOf(BLOCK_SIZE, size - begin)).array(),
                )
                requested++
            }

            val message = nextMessage()
            if (message.id == CHOKE) throw IOException("peer choked us mid-piece")
            if (message.id != PIECE) continue
            val payload = ByteBuffer.wrap(message.payload)
            val pieceIndex = payload.getInt()
            val begin = payload.getInt()
            if (pieceIndex == index) {
                payload.get(piece, begin, payload.remaining())
                received++
            }
        }

        if (!Torrent.sha1(piece).contentEquals(expectedHash)) throw IOException("piece $index failed its hash check")
        return piece
    }

    /**
     * Reads the next message, skipping keep-alives, and keeps track of the
     * state messages (choke, unchoke, bitfield, extension handshake) along the way.
     */
    private fun nextMessage(): Message {
        while (true) {
            val length = input.readInt()
            if (length == 0) continue // keep-alive
            val id = input.readUnsignedByte()
            val payload = ByteArray(length - 1)
            input.readFully(payload) // TCP may hand over a block in pieces, so read until we have it all

            when (id) {
                CHOKE -> choked = true
                UNCHOKE -> choked = false
                BITFIELD -> sawBitfield = true
                EXTENDED -> if (payload.isNotEmpty() && payload[0].toInt() == 0) rememberExtensionIds(payload)
            }
            return Message(id, payload)
        }
    }

    private fun rememberExtensionIds(payload: ByteArray) {
        val handshake = Torrent.dictionary(Bencode.decode(payload.copyOfRange(1, payload.size)))
        val extensions = Torrent.dictionary(handshake["m"] ?: emptyMap<String, Any>())
        (extensions["ut_metadata"] as? Long)?.let { remoteMetadataExtensionId = it.toInt() }
    }

    private fun send(id: Int, payload: ByteArray) {
        output.writeInt(payload.size + 1)
        output.writeByte(id)
        output.write(payload)
        output.flush()
    }

    override fun close() = socket.close()

    companion object {
        // Picked once per run. Letters and digits only, so it can go into the tracker URL as-is.
        val OUR_PEER_ID_TEXT: String = randomPeerId()
        private val OUR_PEER_ID = OUR_PEER_ID_TEXT.toByteArray(Charsets.US_ASCII)

        private val PROTOCOL = "BitTorrent protocol".toByteArray(Charsets.US_ASCII)
        private const val BLOCK_SIZE = 16 * 1024
        private const val MAX_PENDING_REQUESTS = 5

        // The ID we ask peers to use when they send us ut_metadata messages. Any value from 1 to 255 works.
        private const val OUR_METADATA_EXTENSION_ID = 16

        // Message IDs from the spec.
        private const val CHOKE = 0
        private const val UNCHOKE = 1
        private const val INTERESTED = 2
        private const val BITFIELD = 5
        private const val REQUEST = 6
        private const val PIECE = 7
        private const val EXTENDED = 20

        /** Connects and does the opening handshake. With extensions on, we also say we speak BEP 10. */
        fun open(peer: InetSocketAddress, infoHash: ByteArray, withExtensions: Boolean): PeerConnection {
            val socket = Socket()
            try {
                socket.connect(peer, 10_000)
                socket.soTimeout = 30_000 // a peer that goes quiet this long isn't coming back
                return PeerConnection(socket).apply { handshake(infoHash, withExtensions) }
            } catch (e: IOException) {
                socket.close()
                throw e
            }
        }

        private fun randomPeerId(): String {
            val alphabet = "abcdefghijklmnopqrstuvwxyz0123456789"
            val random = SecureRandom()
            // A client tag first, as the common peer ID convention suggests.
            return "-KT0001-" + (1..12).map { alphabet[random.nextInt(alphabet.length)] }.joinToString("")
        }
    }
}
