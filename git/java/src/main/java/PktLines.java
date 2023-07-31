import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.util.Arrays;

/**
 * Git's pkt-line framing: four hex digits giving the length (including those
 * four digits), then the data. "0000" is a flush packet that marks the end of
 * a section, and it carries no data.
 */
final class PktLines {
    private final byte[] data;
    private int position;

    PktLines(byte[] data) {
        this.data = data;
    }

    boolean hasMore() {
        return position + 4 <= data.length;
    }

    /** The next line's data, or null for a flush packet. */
    byte[] next() throws IOException {
        int length = Integer.parseInt(new String(data, position, 4, StandardCharsets.US_ASCII), 16);
        if (length == 0) {
            position += 4;
            return null;
        }
        if (length < 4 || position + length > data.length) {
            throw new IOException("malformed pkt-line at byte " + position);
        }
        byte[] line = Arrays.copyOfRange(data, position + 4, position + length);
        position += length;
        return line;
    }

    /** Whatever comes after the lines read so far. The packfile, after the upload-pack NAK. */
    byte[] rest() {
        return Arrays.copyOfRange(data, position, data.length);
    }

    static void write(ByteArrayOutputStream out, String line) {
        byte[] bytes = line.getBytes(StandardCharsets.UTF_8);
        out.writeBytes(String.format("%04x", bytes.length + 4).getBytes(StandardCharsets.US_ASCII));
        out.writeBytes(bytes);
    }

    static void writeFlush(ByteArrayOutputStream out) {
        out.writeBytes("0000".getBytes(StandardCharsets.US_ASCII));
    }
}
