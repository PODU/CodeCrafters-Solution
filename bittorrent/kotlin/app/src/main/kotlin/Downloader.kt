import java.io.IOException
import java.net.InetSocketAddress
import java.nio.ByteBuffer
import java.nio.channels.FileChannel
import java.nio.file.Path
import java.nio.file.StandardOpenOption
import java.util.concurrent.LinkedBlockingDeque
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import kotlin.concurrent.thread

/**
 * Downloads pieces from several peers at once. Pieces sit in a shared queue
 * and each peer gets its own thread that takes the next one. If a peer fails,
 * its piece goes back in the queue for another peer, and that peer is dropped.
 */
class Downloader(
    private val torrent: Torrent,
    private val peers: List<InetSocketAddress>,
    private val withExtensions: Boolean,
) {
    fun downloadPiece(index: Int, output: Path) = download(listOf(index), output, offsetOverride = 0)

    fun downloadAll(output: Path) = download(torrent.pieceHashes.indices.toList(), output, offsetOverride = -1)

    /**
     * Writes each piece to the file as soon as it arrives. offsetOverride 0 puts
     * everything at the start, for single-piece downloads. -1 puts each piece at
     * its real place in the file.
     */
    private fun download(pieces: List<Int>, output: Path, offsetOverride: Long) {
        if (peers.isEmpty()) throw IOException("the tracker didn't give us any peers")

        val queue = LinkedBlockingDeque(pieces)
        val remaining = AtomicInteger(pieces.size)
        FileChannel.open(
            output, StandardOpenOption.CREATE, StandardOpenOption.WRITE, StandardOpenOption.TRUNCATE_EXISTING,
        ).use { file ->
            peers.take(MAX_PEERS)
                .map { peer -> thread { work(peer, queue, remaining, file, offsetOverride) } }
                .forEach { it.join() }
        }

        if (remaining.get() > 0) {
            throw IOException("every peer failed with ${remaining.get()} piece(s) still missing")
        }
    }

    private fun work(
        peer: InetSocketAddress,
        queue: LinkedBlockingDeque<Int>,
        remaining: AtomicInteger,
        file: FileChannel,
        offsetOverride: Long,
    ) {
        try {
            PeerConnection.open(peer, torrent.infoHash, withExtensions).use { connection ->
                while (remaining.get() > 0) {
                    // Poll rather than take, so we notice when other workers have finished everything.
                    val index = queue.poll(200, TimeUnit.MILLISECONDS) ?: continue
                    try {
                        val piece = connection.downloadPiece(index, torrent.sizeOfPiece(index), torrent.pieceHashes[index])
                        val offset = if (offsetOverride >= 0) offsetOverride else index.toLong() * torrent.pieceLength
                        writeFully(file, piece, offset) // positional writes are safe from several threads
                        remaining.decrementAndGet()
                    } catch (e: Exception) {
                        queue.addFirst(index) // someone else can have a go
                        throw e
                    }
                }
            }
        } catch (e: InterruptedException) {
            Thread.currentThread().interrupt()
        } catch (e: Exception) {
            System.err.println("Giving up on peer ${Tracker.describe(peer)}: ${e.message}")
        }
    }

    private fun writeFully(file: FileChannel, data: ByteArray, offset: Long) {
        val buffer = ByteBuffer.wrap(data)
        while (buffer.hasRemaining()) {
            file.write(buffer, offset + buffer.position())
        }
    }

    private companion object {
        const val MAX_PEERS = 5
    }
}
