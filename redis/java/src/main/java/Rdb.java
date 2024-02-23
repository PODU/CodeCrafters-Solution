import java.io.IOException;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.file.Files;
import java.nio.file.Path;

/**
 * Reads RDB snapshots. Only string values are supported, which covers the
 * challenge. The file layout is described at https://rdb.fnordig.de/file_format.html
 */
final class Rdb {
    private static final int METADATA = 0xFA;
    private static final int RESIZE_DB = 0xFB;
    private static final int EXPIRE_MILLIS = 0xFC;
    private static final int EXPIRE_SECONDS = 0xFD;
    private static final int SELECT_DB = 0xFE;
    private static final int END = 0xFF;
    private static final int STRING_VALUE = 0x00;

    private final ByteBuffer buffer;

    private Rdb(byte[] data) {
        buffer = ByteBuffer.wrap(data);
    }

    /** A missing file just means we start out empty. */
    static void load(Path file, Database db) throws IOException {
        if (Files.isRegularFile(file)) {
            load(Files.readAllBytes(file), db);
        }
    }

    static void load(byte[] data, Database db) throws IOException {
        new Rdb(data).readInto(db);
    }

    private void readInto(Database db) throws IOException {
        byte[] header = new byte[9];
        buffer.get(header);
        if (!Resp.string(header).startsWith("REDIS")) {
            throw new IOException("not an RDB file");
        }

        Long expiresAt = null;
        while (buffer.hasRemaining()) {
            int opcode = buffer.get() & 0xFF;
            switch (opcode) {
                case METADATA -> {
                    readString(); // name
                    readString(); // value
                }
                case SELECT_DB -> readLength();
                case RESIZE_DB -> {
                    readLength(); // how many keys
                    readLength(); // how many of them expire
                }
                case EXPIRE_SECONDS -> expiresAt = (buffer.order(ByteOrder.LITTLE_ENDIAN).getInt() & 0xFFFFFFFFL) * 1000;
                case EXPIRE_MILLIS -> expiresAt = buffer.order(ByteOrder.LITTLE_ENDIAN).getLong();
                case END -> {
                    return; // a checksum follows, which we don't bother checking
                }
                case STRING_VALUE -> {
                    String key = readString();
                    String value = readString();
                    if (expiresAt == null || expiresAt > System.currentTimeMillis()) {
                        db.put(key, value);
                        db.expireAt(key, expiresAt);
                    }
                    expiresAt = null;
                }
                default -> throw new IOException("unsupported RDB value type " + opcode);
            }
        }
    }

    /**
     * The top two bits of the first byte say how the length is stored: 6 bits,
     * 14 bits, or a full 4 bytes. 0b11 means it's not a length at all but one of
     * the special string encodings, which readString deals with.
     */
    private int readLength() throws IOException {
        int first = buffer.get() & 0xFF;
        return switch (first >>> 6) {
            case 0 -> first & 0x3F;
            case 1 -> ((first & 0x3F) << 8) | (buffer.get() & 0xFF);
            case 2 -> buffer.order(ByteOrder.BIG_ENDIAN).getInt();
            default -> throw new IOException("expected a length but found encoding " + (first & 0x3F));
        };
    }

    private String readString() throws IOException {
        int first = buffer.get(buffer.position()) & 0xFF;
        if (first >>> 6 == 3) {
            buffer.get();
            // Small numbers are stored as little-endian integers rather than text.
            return switch (first & 0x3F) {
                case 0 -> Integer.toString(buffer.get());
                case 1 -> Integer.toString(buffer.order(ByteOrder.LITTLE_ENDIAN).getShort());
                case 2 -> Integer.toString(buffer.order(ByteOrder.LITTLE_ENDIAN).getInt());
                default -> throw new IOException("LZF-compressed strings aren't supported");
            };
        }
        byte[] bytes = new byte[readLength()];
        buffer.get(bytes);
        return Resp.string(bytes);
    }
}
