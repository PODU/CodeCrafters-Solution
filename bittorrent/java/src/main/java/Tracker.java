import java.io.IOException;
import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.net.URI;
import java.net.http.HttpClient;
import java.net.http.HttpRequest;
import java.net.http.HttpResponse;
import java.nio.charset.StandardCharsets;
import java.time.Duration;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;

/** Asks an HTTP tracker which peers have the torrent. */
final class Tracker {
    private Tracker() { }

    static List<InetSocketAddress> peers(String trackerUrl, byte[] infoHash, long bytesLeft)
            throws IOException, InterruptedException {
        String query = "info_hash=" + percentEncode(infoHash)
                + "&peer_id=" + PeerConnection.OUR_PEER_ID_TEXT
                + "&port=6881&uploaded=0&downloaded=0"
                + "&left=" + bytesLeft
                + "&compact=1";
        URI uri = URI.create(trackerUrl + (trackerUrl.contains("?") ? "&" : "?") + query);

        HttpClient client = HttpClient.newBuilder()
                .followRedirects(HttpClient.Redirect.NORMAL)
                .connectTimeout(Duration.ofSeconds(10))
                .build();
        HttpResponse<byte[]> response = client.send(
                HttpRequest.newBuilder(uri).timeout(Duration.ofSeconds(20)).GET().build(),
                HttpResponse.BodyHandlers.ofByteArray());
        if (response.statusCode() != 200) {
            throw new IOException("tracker answered with HTTP " + response.statusCode());
        }

        Map<String, Object> answer = Torrent.dictionary(Bencode.decode(response.body()));
        if (answer.get("failure reason") instanceof byte[] reason) {
            throw new IOException("tracker refused: " + new String(reason, StandardCharsets.UTF_8));
        }
        return decodeCompactPeers((byte[]) answer.get("peers"));
    }

    /** Compact format: 6 bytes per peer, a 4-byte IPv4 address then a 2-byte big-endian port. */
    private static List<InetSocketAddress> decodeCompactPeers(byte[] compact) throws IOException {
        List<InetSocketAddress> peers = new ArrayList<>();
        for (int i = 0; i + 6 <= compact.length; i += 6) {
            byte[] address = {compact[i], compact[i + 1], compact[i + 2], compact[i + 3]};
            int port = ((compact[i + 4] & 0xFF) << 8) | (compact[i + 5] & 0xFF);
            peers.add(new InetSocketAddress(InetAddress.getByAddress(address), port));
        }
        return peers;
    }

    /** URL-encodes raw bytes. The info hash is binary, so URLEncoder (which wants text) won't do. */
    private static String percentEncode(byte[] bytes) {
        StringBuilder sb = new StringBuilder();
        for (byte b : bytes) {
            char c = (char) (b & 0xFF);
            boolean unreserved = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')
                    || c == '-' || c == '_' || c == '.' || c == '~';
            if (unreserved) {
                sb.append(c);
            } else {
                sb.append('%').append(String.format("%02X", b & 0xFF));
            }
        }
        return sb.toString();
    }

    static String describe(InetSocketAddress peer) {
        return peer.getAddress().getHostAddress() + ":" + peer.getPort();
    }
}
