package codecrafters_bittorrent

import java.io.IOException
import java.net.InetSocketAddress
import java.nio.ByteBuffer
import java.nio.channels.FileChannel
import java.nio.file.{Path, StandardOpenOption}
import java.util.concurrent.{LinkedBlockingDeque, TimeUnit}
import java.util.concurrent.atomic.AtomicInteger
import scala.util.Using

/**
 * Downloads pieces from several peers at once. Pieces sit in a shared queue
 * and each peer gets its own thread that takes the next one. If a peer fails,
 * its piece goes back in the queue for another peer, and that peer is dropped.
 */
final class Downloader(torrent: Torrent, peers: Seq[InetSocketAddress], withExtensions: Boolean):
  private val MaxPeers = 5

  def downloadPiece(index: Int, output: Path): Unit =
    download(Seq(index), output, offsetOverride = 0)

  def downloadAll(output: Path): Unit =
    download(torrent.pieceHashes.indices, output, offsetOverride = -1)

  /**
   * Writes each piece to the file as soon as it arrives. offsetOverride 0 puts
   * everything at the start, for single-piece downloads. -1 puts each piece at
   * its real place in the file.
   */
  private def download(pieces: Seq[Int], output: Path, offsetOverride: Long): Unit =
    if peers.isEmpty then throw new IOException("the tracker didn't give us any peers")

    // java.lang.Integer rather than Int, so an empty poll() comes back as null instead of 0.
    val queue = new LinkedBlockingDeque[Integer]()
    pieces.foreach(index => queue.add(Integer.valueOf(index)))
    val remaining = new AtomicInteger(pieces.size)

    Using.resource(FileChannel.open(output,
        StandardOpenOption.CREATE, StandardOpenOption.WRITE, StandardOpenOption.TRUNCATE_EXISTING)) { file =>
      val workers = peers.take(MaxPeers).map { peer =>
        val worker = new Thread(() => work(peer, queue, remaining, file, offsetOverride))
        worker.start()
        worker
      }
      workers.foreach(_.join())
    }

    if remaining.get() > 0 then
      throw new IOException(s"every peer failed with ${remaining.get()} piece(s) still missing")

  private def work(
      peer: InetSocketAddress,
      queue: LinkedBlockingDeque[Integer],
      remaining: AtomicInteger,
      file: FileChannel,
      offsetOverride: Long
  ): Unit =
    try
      Using.resource(PeerConnection.open(peer, torrent.infoHash, withExtensions)) { connection =>
        while remaining.get() > 0 do
          // Poll rather than take, so we notice when other workers have finished everything.
          val next = queue.poll(200, TimeUnit.MILLISECONDS)
          if next != null then
            val index = next.intValue
            try
              val piece = connection.downloadPiece(index, torrent.sizeOfPiece(index), torrent.pieceHashes(index))
              val offset = if offsetOverride >= 0 then offsetOverride else index.toLong * torrent.pieceLength
              writeAt(file, piece, offset)
              remaining.decrementAndGet()
            catch
              case e: (IOException | RuntimeException) =>
                queue.addFirst(next) // someone else can have a go
                throw e
      }
    catch
      case _: InterruptedException => Thread.currentThread().interrupt()
      case e: (IOException | RuntimeException) =>
        System.err.println(s"Giving up on peer ${Tracker.describe(peer)}: ${e.getMessage}")

  /** Positional writes are safe from several threads. */
  private def writeAt(file: FileChannel, bytes: Array[Byte], offset: Long): Unit =
    val buffer = ByteBuffer.wrap(bytes)
    var position = offset
    while buffer.hasRemaining do position += file.write(buffer, position)
