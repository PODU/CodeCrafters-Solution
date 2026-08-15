import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;

/**
 * Reads Kafka's primitive types from a byte buffer. Everything is big-endian.
 * "Compact" types belong to the newer flexible versions: their lengths are
 * unsigned varints holding length + 1, so 0 can mean null.
 */
final class WireReader {
    private final ByteBuffer buffer;

    WireReader(byte[] data) {
        this.buffer = ByteBuffer.wrap(data);
    }

    WireReader(byte[] data, int offset, int length) {
        this.buffer = ByteBuffer.wrap(data, offset, length);
    }

    byte int8() {
        return buffer.get();
    }

    short int16() {
        return buffer.getShort();
    }

    int int32() {
        return buffer.getInt();
    }

    long int64() {
        return buffer.getLong();
    }

    byte[] uuid() {
        return bytes(16);
    }

    byte[] bytes(int count) {
        byte[] bytes = new byte[count];
        buffer.get(bytes);
        return bytes;
    }

    /** Seven bits per byte, low bits first. The top bit says another byte follows. */
    int unsignedVarint() {
        int value = 0;
        int shift = 0;
        while (true) {
            int b = buffer.get() & 0xFF;
            value |= (b & 0x7F) << shift;
            if ((b & 0x80) == 0) {
                return value;
            }
            shift += 7;
        }
    }

    /** Signed varints are zigzag encoded, so small negative numbers stay small: 0, -1, 1, -2... */
    int varint() {
        int raw = unsignedVarint();
        return (raw >>> 1) ^ -(raw & 1);
    }

    long varlong() {
        long raw = 0;
        int shift = 0;
        while (true) {
            int b = buffer.get() & 0xFF;
            raw |= (long) (b & 0x7F) << shift;
            if ((b & 0x80) == 0) {
                break;
            }
            shift += 7;
        }
        return (raw >>> 1) ^ -(raw & 1);
    }

    /** The old-style string: an int16 length, -1 for null. */
    String nullableString() {
        short length = int16();
        return length < 0 ? null : new String(bytes(length), StandardCharsets.UTF_8);
    }

    String compactString() {
        int length = unsignedVarint() - 1;
        return length < 0 ? null : new String(bytes(length), StandardCharsets.UTF_8);
    }

    /** Number of elements in a compact array, or -1 for a null one. */
    int compactArrayLength() {
        return unsignedVarint() - 1;
    }

    /** COMPACT_RECORDS: raw record batch bytes, possibly null. */
    byte[] compactBytes() {
        int length = unsignedVarint() - 1;
        return length < 0 ? null : bytes(length);
    }

    /** Tagged fields are optional extras. We don't use any, so we just step over them. */
    void skipTaggedFields() {
        int count = unsignedVarint();
        for (int i = 0; i < count; i++) {
            unsignedVarint(); // tag
            bytes(unsignedVarint());
        }
    }

    int position() {
        return buffer.position();
    }

    void position(int position) {
        buffer.position(position);
    }

    boolean hasRemaining() {
        return buffer.hasRemaining();
    }

    int remaining() {
        return buffer.remaining();
    }
}
