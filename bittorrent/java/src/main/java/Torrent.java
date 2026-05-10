import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;
import java.util.ArrayList;
import java.util.HexFormat;
import java.util.List;
import java.util.Map;

/** What we need to know about a single-file torrent, whether it came from a .torrent file or a magnet link. */
record Torrent(String trackerUrl, byte[] infoHash, long length, int pieceLength, List<byte[]> pieceHashes) {

    static Torrent fromFile(Path file) throws IOException {
        Map<String, Object> metainfo = dictionary(Bencode.decode(Files.readAllBytes(file)));
        String announce = new String((byte[]) metainfo.get("announce"), StandardCharsets.UTF_8);
        Map<String, Object> info = dictionary(metainfo.get("info"));
        // The info hash is the SHA-1 of the info dictionary exactly as bencoded.
        return fromInfo(announce, info, sha1(Bencode.encode(info)));
    }

    /** For magnet links, where the info dictionary arrives from a peer instead of a file. */
    static Torrent fromInfo(String trackerUrl, Map<String, Object> info, byte[] infoHash) {
        byte[] pieces = (byte[]) info.get("pieces");
        List<byte[]> hashes = new ArrayList<>();
        for (int i = 0; i < pieces.length; i += 20) {
            byte[] hash = new byte[20];
            System.arraycopy(pieces, i, hash, 0, 20);
            hashes.add(hash);
        }
        long length = (Long) info.get("length");
        int pieceLength = ((Long) info.get("piece length")).intValue();
        return new Torrent(trackerUrl, infoHash, length, pieceLength, hashes);
    }

    // The last piece is usually short.
    int sizeOfPiece(int index) {
        return (int) Math.min(pieceLength, length - (long) index * pieceLength);
    }

    String describe() {
        StringBuilder text = new StringBuilder()
                .append("Tracker URL: ").append(trackerUrl).append('\n')
                .append("Length: ").append(length).append('\n')
                .append("Info Hash: ").append(hex(infoHash)).append('\n')
                .append("Piece Length: ").append(pieceLength).append('\n')
                .append("Piece Hashes:");
        pieceHashes.forEach(hash -> text.append('\n').append(hex(hash)));
        return text.toString();
    }

    @SuppressWarnings("unchecked")
    static Map<String, Object> dictionary(Object value) {
        return (Map<String, Object>) value;
    }

    static byte[] sha1(byte[] data) {
        try {
            return MessageDigest.getInstance("SHA-1").digest(data);
        } catch (NoSuchAlgorithmException e) {
            throw new IllegalStateException("every JVM has SHA-1", e);
        }
    }

    static String hex(byte[] bytes) {
        return HexFormat.of().formatHex(bytes);
    }
}
