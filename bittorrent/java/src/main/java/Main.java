import com.google.gson.Gson;
import com.google.gson.GsonBuilder;
import java.io.IOException;
import java.net.InetSocketAddress;
import java.nio.charset.StandardCharsets;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

public class Main {
    // Without disableHtmlEscaping, Gson would print = as =, which no tester or human wants.
    private static final Gson GSON = new GsonBuilder().disableHtmlEscaping().create();

    // Magnet links don't tell us the file size, but trackers want a "left" value, and any non-zero one does.
    private static final long UNKNOWN_LENGTH = 999;

    public static void main(String[] args) throws Exception {
        if (args.length < 2) {
            System.err.println("Usage: ./your_program.sh <command> [args...]");
            System.exit(1);
        }

        try {
            switch (args[0]) {
                case "decode" -> System.out.println(GSON.toJson(toJson(
                        Bencode.decode(args[1].getBytes(StandardCharsets.UTF_8)))));
                case "info" -> System.out.println(Torrent.fromFile(Path.of(args[1])).describe());
                case "peers" -> {
                    Torrent torrent = Torrent.fromFile(Path.of(args[1]));
                    for (InetSocketAddress peer : Tracker.peers(torrent.trackerUrl(), torrent.infoHash(), torrent.length())) {
                        System.out.println(Tracker.describe(peer));
                    }
                }
                case "handshake" -> {
                    Torrent torrent = Torrent.fromFile(Path.of(args[1]));
                    try (PeerConnection connection = PeerConnection.open(parsePeer(args[2]), torrent.infoHash(), false)) {
                        System.out.println("Peer ID: " + Torrent.hex(connection.remotePeerId()));
                    }
                }
                case "download_piece" -> {
                    Torrent torrent = Torrent.fromFile(Path.of(args[3]));
                    downloaderFor(torrent, false).downloadPiece(Integer.parseInt(args[4]), Path.of(args[2]));
                }
                case "download" -> {
                    Torrent torrent = Torrent.fromFile(Path.of(args[3]));
                    downloaderFor(torrent, false).downloadAll(Path.of(args[2]));
                }
                case "magnet_parse" -> {
                    Magnet magnet = Magnet.parse(args[1]);
                    System.out.println("Tracker URL: " + magnet.trackerUrl());
                    System.out.println("Info Hash: " + Torrent.hex(magnet.infoHash()));
                }
                case "magnet_handshake" -> magnetHandshake(Magnet.parse(args[1]));
                case "magnet_info" -> System.out.println(magnetTorrent(Magnet.parse(args[1])).describe());
                case "magnet_download_piece" -> {
                    Torrent torrent = magnetTorrent(Magnet.parse(args[3]));
                    downloaderFor(torrent, true).downloadPiece(Integer.parseInt(args[4]), Path.of(args[2]));
                }
                case "magnet_download" -> {
                    Torrent torrent = magnetTorrent(Magnet.parse(args[3]));
                    downloaderFor(torrent, true).downloadAll(Path.of(args[2]));
                }
                default -> {
                    System.err.println("Unknown command: " + args[0]);
                    System.exit(1);
                }
            }
        } catch (IOException | IllegalArgumentException e) {
            System.err.println("Error: " + e.getMessage());
            System.exit(1);
        }
    }

    private static Downloader downloaderFor(Torrent torrent, boolean withExtensions) throws IOException, InterruptedException {
        return new Downloader(torrent, Tracker.peers(torrent.trackerUrl(), torrent.infoHash(), torrent.length()), withExtensions);
    }

    private static void magnetHandshake(Magnet magnet) throws IOException, InterruptedException {
        for (InetSocketAddress peer : Tracker.peers(magnet.trackerUrl(), magnet.infoHash(), UNKNOWN_LENGTH)) {
            try (PeerConnection connection = PeerConnection.open(peer, magnet.infoHash(), true)) {
                connection.exchangeExtensionHandshakes();
                System.out.println("Peer ID: " + Torrent.hex(connection.remotePeerId()));
                if (connection.remoteMetadataExtensionId() != null) {
                    System.out.println("Peer Metadata Extension ID: " + connection.remoteMetadataExtensionId());
                }
                return;
            } catch (IOException e) {
                System.err.println("Skipping peer " + Tracker.describe(peer) + ": " + e.getMessage());
            }
        }
        throw new IOException("couldn't complete a handshake with any peer");
    }

    /** Turns a magnet link into a full torrent by asking peers for the info dictionary, one peer at a time. */
    private static Torrent magnetTorrent(Magnet magnet) throws IOException, InterruptedException {
        for (InetSocketAddress peer : Tracker.peers(magnet.trackerUrl(), magnet.infoHash(), UNKNOWN_LENGTH)) {
            try (PeerConnection connection = PeerConnection.open(peer, magnet.infoHash(), true)) {
                connection.exchangeExtensionHandshakes();
                return Torrent.fromInfo(magnet.trackerUrl(), connection.fetchMetadata(magnet.infoHash()), magnet.infoHash());
            } catch (IOException e) {
                System.err.println("Skipping peer " + Tracker.describe(peer) + ": " + e.getMessage());
            }
        }
        throw new IOException("no peer would give us the torrent's metadata");
    }

    private static InetSocketAddress parsePeer(String text) {
        int colon = text.lastIndexOf(':');
        return new InetSocketAddress(text.substring(0, colon), Integer.parseInt(text.substring(colon + 1)));
    }

    /** Swaps bencode's raw types for ones Gson prints nicely: byte strings become text. */
    private static Object toJson(Object value) {
        return switch (value) {
            case byte[] bytes -> new String(bytes, StandardCharsets.UTF_8);
            case List<?> list -> {
                List<Object> out = new ArrayList<>();
                list.forEach(item -> out.add(toJson(item)));
                yield out;
            }
            case Map<?, ?> map -> {
                Map<String, Object> out = new LinkedHashMap<>();
                // Keys were kept as Latin-1 to preserve their bytes. Read those bytes as UTF-8 for display.
                map.forEach((key, item) -> out.put(
                        new String(((String) key).getBytes(StandardCharsets.ISO_8859_1), StandardCharsets.UTF_8),
                        toJson(item)));
                yield out;
            }
            default -> value;
        };
    }
}
