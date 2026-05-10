import java.io.BufferedInputStream;
import java.io.BufferedOutputStream;
import java.io.Closeable;
import java.io.DataInputStream;
import java.io.DataOutputStream;
import java.io.IOException;
import java.net.InetSocketAddress;
import java.net.Socket;
import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;
import java.security.SecureRandom;
import java.util.Arrays;
import java.util.Map;

/** One TCP connection to one peer, speaking the BitTorrent peer protocol (BEP 3) and the extension protocol (BEP 10). */
final class PeerConnection implements Closeable {
    // Picked once per run. Letters and digits only, so it can go into the tracker URL as-is.
    static final String OUR_PEER_ID_TEXT = randomPeerId();
    private static final byte[] OUR_PEER_ID = OUR_PEER_ID_TEXT.getBytes(StandardCharsets.US_ASCII);

    private static final byte[] PROTOCOL = "BitTorrent protocol".getBytes(StandardCharsets.US_ASCII);
    private static final int BLOCK_SIZE = 16 * 1024;
    private static final int MAX_PENDING_REQUESTS = 5;

    // The ID we ask peers to use when they send us ut_metadata messages. Any value from 1 to 255 works.
    private static final int OUR_METADATA_EXTENSION_ID = 16;

    private static final int CHOKE = 0;
    private static final int UNCHOKE = 1;
    private static final int INTERESTED = 2;
    private static final int BITFIELD = 5;
    private static final int REQUEST = 6;
    private static final int PIECE = 7;
    private static final int EXTENDED = 20;

    record Message(int id, byte[] payload) { }

    private final Socket socket;
    private final DataInputStream in;
    private final DataOutputStream out;

    private byte[] remotePeerId;
    private boolean remoteSupportsExtensions;
    private Integer remoteMetadataExtensionId;
    private boolean sawBitfield;
    private boolean choked = true;
    private boolean sentInterested;

    private PeerConnection(Socket socket) throws IOException {
        this.socket = socket;
        this.in = new DataInputStream(new BufferedInputStream(socket.getInputStream()));
        this.out = new DataOutputStream(new BufferedOutputStream(socket.getOutputStream()));
    }

    /** Connects and does the opening handshake. With extensions on, we also say we speak BEP 10. */
    static PeerConnection open(InetSocketAddress peer, byte[] infoHash, boolean withExtensions) throws IOException {
        Socket socket = new Socket();
        try {
            socket.connect(peer, 10_000);
            socket.setSoTimeout(30_000); // a peer that goes quiet this long isn't coming back
            PeerConnection conn = new PeerConnection(socket);
            conn.handshake(infoHash, withExtensions);
            return conn;
        } catch (IOException e) {
            socket.close();
            throw e;
        }
    }

    private void handshake(byte[] infoHash, boolean withExtensions) throws IOException {
        byte[] reserved = new byte[8];
        if (withExtensions) {
            reserved[5] = 0x10; // bit 20 from the right says "I support the extension protocol"
        }
        out.writeByte(PROTOCOL.length);
        out.write(PROTOCOL);
        out.write(reserved);
        out.write(infoHash);
        out.write(OUR_PEER_ID);
        out.flush();

        int protocolLength = in.readUnsignedByte();
        byte[] protocol = in.readNBytes(protocolLength);
        byte[] theirReserved = in.readNBytes(8);
        byte[] theirInfoHash = in.readNBytes(20);
        remotePeerId = in.readNBytes(20);
        if (!Arrays.equals(protocol, PROTOCOL) || remotePeerId.length != 20) {
            throw new IOException("peer didn't answer with a BitTorrent handshake");
        }
        if (!Arrays.equals(theirInfoHash, infoHash)) {
            throw new IOException("peer is serving a different torrent");
        }
        remoteSupportsExtensions = (theirReserved[5] & 0x10) != 0;
    }

    byte[] remotePeerId() {
        return remotePeerId;
    }

    /** The peer's ID for ut_metadata, or null if it doesn't support it. */
    Integer remoteMetadataExtensionId() {
        return remoteMetadataExtensionId;
    }

    /**
     * Waits for the peer's bitfield, then trades extension handshakes if the
     * peer supports them. Afterwards we know which ID it wants for ut_metadata.
     */
    void exchangeExtensionHandshakes() throws IOException {
        while (!sawBitfield) {
            nextMessage();
        }
        if (!remoteSupportsExtensions) {
            return;
        }
        byte[] dictionary = Bencode.encode(Map.of("m", Map.of("ut_metadata", (long) OUR_METADATA_EXTENSION_ID)));
        send(EXTENDED, concat(new byte[] {0}, dictionary));
        while (remoteMetadataExtensionId == null) {
            nextMessage();
        }
    }

    /** Asks for the torrent's info dictionary over ut_metadata (BEP 9), and checks it against the info hash. */
    Map<String, Object> fetchMetadata(byte[] infoHash) throws IOException {
        if (remoteMetadataExtensionId == null) {
            throw new IOException("peer doesn't support the metadata extension");
        }
        byte[] request = Bencode.encode(Map.of("msg_type", 0L, "piece", 0L));
        send(EXTENDED, concat(new byte[] {remoteMetadataExtensionId.byteValue()}, request));

        while (true) {
            Message message = nextMessage();
            if (message.id() != EXTENDED || (message.payload()[0] & 0xFF) != OUR_METADATA_EXTENSION_ID) {
                continue;
            }
            // The payload is a bencoded header, and the metadata itself follows straight after it.
            byte[] body = Arrays.copyOfRange(message.payload(), 1, message.payload().length);
            int[] headerEnd = new int[1];
            Map<String, Object> header = Torrent.dictionary(Bencode.decodePrefix(body, headerEnd));
            if ((Long) header.get("msg_type") != 1) {
                throw new IOException("peer rejected our metadata request");
            }
            byte[] metadata = Arrays.copyOfRange(body, headerEnd[0], body.length);
            if (!Arrays.equals(Torrent.sha1(metadata), infoHash)) {
                throw new IOException("metadata from peer doesn't match the info hash");
            }
            return Torrent.dictionary(Bencode.decode(metadata));
        }
    }

    /** Downloads one piece in 16 KiB blocks, keeping a few requests in flight, and checks its hash. */
    byte[] downloadPiece(int index, int size, byte[] expectedHash) throws IOException {
        if (!sentInterested) {
            send(INTERESTED, new byte[0]);
            sentInterested = true;
        }
        while (choked) {
            nextMessage();
        }

        byte[] piece = new byte[size];
        int blockCount = (size + BLOCK_SIZE - 1) / BLOCK_SIZE;
        int requested = 0;
        int received = 0;
        while (received < blockCount) {
            // Asking for one block at a time means a round trip per block. A few at once keeps the pipe full.
            while (requested < blockCount && requested - received < MAX_PENDING_REQUESTS) {
                int begin = requested * BLOCK_SIZE;
                send(REQUEST, ByteBuffer.allocate(12)
                        .putInt(index).putInt(begin).putInt(Math.min(BLOCK_SIZE, size - begin)).array());
                requested++;
            }

            Message message = nextMessage();
            if (message.id() == CHOKE) {
                throw new IOException("peer choked us mid-piece");
            }
            if (message.id() != PIECE) {
                continue;
            }
            ByteBuffer payload = ByteBuffer.wrap(message.payload());
            int pieceIndex = payload.getInt();
            int begin = payload.getInt();
            if (pieceIndex == index) {
                payload.get(piece, begin, payload.remaining());
                received++;
            }
        }

        if (!Arrays.equals(Torrent.sha1(piece), expectedHash)) {
            throw new IOException("piece " + index + " failed its hash check");
        }
        return piece;
    }

    /**
     * Reads the next message, skipping keep-alives, and keeps track of the
     * state messages (choke, unchoke, bitfield, extension handshake) along the way.
     */
    private Message nextMessage() throws IOException {
        while (true) {
            int length = in.readInt();
            if (length == 0) {
                continue; // keep-alive
            }
            int id = in.readUnsignedByte();
            byte[] payload = new byte[length - 1];
            in.readFully(payload); // TCP may hand over a block in pieces, so read until we have it all

            switch (id) {
                case CHOKE -> choked = true;
                case UNCHOKE -> choked = false;
                case BITFIELD -> sawBitfield = true;
                case EXTENDED -> {
                    if (payload.length > 0 && payload[0] == 0) {
                        rememberExtensionIds(payload);
                    }
                }
                default -> { }
            }
            return new Message(id, payload);
        }
    }

    private void rememberExtensionIds(byte[] payload) {
        Map<String, Object> handshake = Torrent.dictionary(Bencode.decode(Arrays.copyOfRange(payload, 1, payload.length)));
        Map<String, Object> extensions = Torrent.dictionary(handshake.getOrDefault("m", Map.of()));
        if (extensions.get("ut_metadata") instanceof Long id) {
            remoteMetadataExtensionId = id.intValue();
        }
    }

    private void send(int id, byte[] payload) throws IOException {
        out.writeInt(payload.length + 1);
        out.writeByte(id);
        out.write(payload);
        out.flush();
    }

    @Override
    public void close() throws IOException {
        socket.close();
    }

    private static byte[] concat(byte[] a, byte[] b) {
        byte[] out = Arrays.copyOf(a, a.length + b.length);
        System.arraycopy(b, 0, out, a.length, b.length);
        return out;
    }

    private static String randomPeerId() {
        String alphabet = "abcdefghijklmnopqrstuvwxyz0123456789";
        SecureRandom random = new SecureRandom();
        StringBuilder id = new StringBuilder("-JT0001-"); // a client tag, as the common peer ID convention suggests
        while (id.length() < 20) {
            id.append(alphabet.charAt(random.nextInt(alphabet.length())));
        }
        return id.toString();
    }
}
