import java.io.IOException;
import java.net.InetSocketAddress;
import java.nio.ByteBuffer;
import java.nio.channels.FileChannel;
import java.nio.file.Path;
import java.nio.file.StandardOpenOption;
import java.util.ArrayList;
import java.util.List;
import java.util.concurrent.LinkedBlockingDeque;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicInteger;

/**
 * Downloads pieces from several peers at once. Pieces sit in a shared queue
 * and each peer gets its own thread that takes the next one. If a peer fails,
 * its piece goes back in the queue for another peer, and that peer is dropped.
 */
final class Downloader {
    private static final int MAX_PEERS = 5;

    private final Torrent torrent;
    private final List<InetSocketAddress> peers;
    private final boolean withExtensions;

    Downloader(Torrent torrent, List<InetSocketAddress> peers, boolean withExtensions) {
        this.torrent = torrent;
        this.peers = peers;
        this.withExtensions = withExtensions;
    }

    void downloadPiece(int index, Path output) throws IOException, InterruptedException {
        download(List.of(index), output, 0);
    }

    void downloadAll(Path output) throws IOException, InterruptedException {
        List<Integer> all = new ArrayList<>();
        for (int i = 0; i < torrent.pieceHashes().size(); i++) {
            all.add(i);
        }
        download(all, output, -1);
    }

    /**
     * Writes each piece to the file as soon as it arrives. offsetOverride 0 puts
     * everything at the start, for single-piece downloads. -1 puts each piece at
     * its real place in the file.
     */
    private void download(List<Integer> pieces, Path output, long offsetOverride) throws IOException, InterruptedException {
        if (peers.isEmpty()) {
            throw new IOException("the tracker didn't give us any peers");
        }

        LinkedBlockingDeque<Integer> queue = new LinkedBlockingDeque<>(pieces);
        AtomicInteger remaining = new AtomicInteger(pieces.size());
        try (FileChannel file = FileChannel.open(output,
                StandardOpenOption.CREATE, StandardOpenOption.WRITE, StandardOpenOption.TRUNCATE_EXISTING)) {

            List<Thread> workers = new ArrayList<>();
            for (InetSocketAddress peer : peers.subList(0, Math.min(MAX_PEERS, peers.size()))) {
                Thread worker = new Thread(() -> work(peer, queue, remaining, file, offsetOverride));
                worker.start();
                workers.add(worker);
            }
            for (Thread worker : workers) {
                worker.join();
            }
        }

        if (remaining.get() > 0) {
            throw new IOException("every peer failed with " + remaining.get() + " piece(s) still missing");
        }
    }

    private void work(InetSocketAddress peer, LinkedBlockingDeque<Integer> queue, AtomicInteger remaining,
                      FileChannel file, long offsetOverride) {
        try (PeerConnection connection = PeerConnection.open(peer, torrent.infoHash(), withExtensions)) {
            while (remaining.get() > 0) {
                // Poll rather than take, so we notice when other workers have finished everything.
                Integer index = queue.poll(200, TimeUnit.MILLISECONDS);
                if (index == null) {
                    continue;
                }
                try {
                    byte[] piece = connection.downloadPiece(index, torrent.sizeOfPiece(index), torrent.pieceHashes().get(index));
                    long offset = offsetOverride >= 0 ? offsetOverride : (long) index * torrent.pieceLength();
                    file.write(ByteBuffer.wrap(piece), offset); // positional writes are safe from several threads
                    remaining.decrementAndGet();
                } catch (IOException | RuntimeException e) {
                    queue.addFirst(index); // someone else can have a go
                    throw e;
                }
            }
        } catch (IOException | RuntimeException e) {
            System.err.println("Giving up on peer " + Tracker.describe(peer) + ": " + e.getMessage());
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
        }
    }
}
