import java.io.IOException
import java.net.InetSocketAddress
import java.nio.file.Path
import kotlin.system.exitProcess

// Magnet links don't tell us the file size, but trackers want a "left" value, and any non-zero one does.
private const val UNKNOWN_LENGTH = 999L

fun main(args: Array<String>) {
    if (args.size < 2) {
        System.err.println("Usage: ./your_program.sh <command> [args...]")
        exitProcess(1)
    }

    try {
        runCommand(args)
    } catch (e: IOException) {
        fail(e)
    } catch (e: IllegalArgumentException) {
        fail(e)
    }
}

private fun fail(e: Exception): Nothing {
    System.err.println("Error: ${e.message}")
    exitProcess(1)
}

private fun runCommand(args: Array<String>) {
    when (args[0]) {
        "decode" -> println(Json.write(Bencode.decode(args[1].toByteArray(Charsets.UTF_8))))
        "info" -> println(Torrent.fromFile(Path.of(args[1])).describe())
        "peers" -> {
            val torrent = Torrent.fromFile(Path.of(args[1]))
            Tracker.peers(torrent.trackerUrl, torrent.infoHash, torrent.length).forEach { println(Tracker.describe(it)) }
        }
        "handshake" -> {
            val torrent = Torrent.fromFile(Path.of(args[1]))
            PeerConnection.open(parsePeer(args[2]), torrent.infoHash, withExtensions = false).use {
                println("Peer ID: ${Torrent.hex(it.remotePeerId)}")
            }
        }
        "download_piece" -> {
            val torrent = Torrent.fromFile(Path.of(args[3]))
            downloaderFor(torrent, withExtensions = false).downloadPiece(args[4].toInt(), Path.of(args[2]))
        }
        "download" -> {
            val torrent = Torrent.fromFile(Path.of(args[3]))
            downloaderFor(torrent, withExtensions = false).downloadAll(Path.of(args[2]))
        }
        "magnet_parse" -> {
            val magnet = Magnet.parse(args[1])
            println("Tracker URL: ${magnet.trackerUrl}")
            println("Info Hash: ${Torrent.hex(magnet.infoHash)}")
        }
        "magnet_handshake" -> magnetHandshake(Magnet.parse(args[1]))
        "magnet_info" -> println(magnetTorrent(Magnet.parse(args[1])).describe())
        "magnet_download_piece" -> {
            val torrent = magnetTorrent(Magnet.parse(args[3]))
            downloaderFor(torrent, withExtensions = true).downloadPiece(args[4].toInt(), Path.of(args[2]))
        }
        "magnet_download" -> {
            val torrent = magnetTorrent(Magnet.parse(args[3]))
            downloaderFor(torrent, withExtensions = true).downloadAll(Path.of(args[2]))
        }
        else -> {
            System.err.println("Unknown command: ${args[0]}")
            exitProcess(1)
        }
    }
}

private fun downloaderFor(torrent: Torrent, withExtensions: Boolean): Downloader =
    Downloader(torrent, Tracker.peers(torrent.trackerUrl, torrent.infoHash, torrent.length), withExtensions)

private fun magnetHandshake(magnet: Magnet) {
    for (peer in Tracker.peers(magnet.trackerUrl, magnet.infoHash, UNKNOWN_LENGTH)) {
        try {
            PeerConnection.open(peer, magnet.infoHash, withExtensions = true).use { connection ->
                connection.exchangeExtensionHandshakes()
                println("Peer ID: ${Torrent.hex(connection.remotePeerId)}")
                connection.remoteMetadataExtensionId?.let { println("Peer Metadata Extension ID: $it") }
            }
            return
        } catch (e: IOException) {
            System.err.println("Skipping peer ${Tracker.describe(peer)}: ${e.message}")
        }
    }
    throw IOException("couldn't complete a handshake with any peer")
}

/** Turns a magnet link into a full torrent by asking peers for the info dictionary, one peer at a time. */
private fun magnetTorrent(magnet: Magnet): Torrent {
    val trackerUrl = magnet.trackerUrl
    for (peer in Tracker.peers(trackerUrl, magnet.infoHash, UNKNOWN_LENGTH)) {
        try {
            PeerConnection.open(peer, magnet.infoHash, withExtensions = true).use { connection ->
                connection.exchangeExtensionHandshakes()
                // peers() would have thrown without a tracker URL, so it's set here.
                return Torrent.fromInfo(trackerUrl!!, connection.fetchMetadata(magnet.infoHash), magnet.infoHash)
            }
        } catch (e: IOException) {
            System.err.println("Skipping peer ${Tracker.describe(peer)}: ${e.message}")
        }
    }
    throw IOException("no peer would give us the torrent's metadata")
}

private fun parsePeer(text: String): InetSocketAddress {
    val colon = text.lastIndexOf(':')
    return InetSocketAddress(text.substring(0, colon), text.substring(colon + 1).toInt())
}
