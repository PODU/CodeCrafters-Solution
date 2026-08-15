import java.io.ByteArrayOutputStream;
import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;
import java.util.List;
import java.util.function.Consumer;

/** Writes Kafka's primitive types. The mirror image of WireReader. */
final class WireWriter {
    private final ByteArrayOutputStream out = new ByteArrayOutputStream();

    WireWriter int8(int value) {
        out.write(value);
        return this;
    }

    WireWriter bool(boolean value) {
        return int8(value ? 1 : 0);
    }

    WireWriter int16(int value) {
        out.writeBytes(ByteBuffer.allocate(2).putShort((short) value).array());
        return this;
    }

    WireWriter int32(int value) {
        out.writeBytes(ByteBuffer.allocate(4).putInt(value).array());
        return this;
    }

    WireWriter int64(long value) {
        out.writeBytes(ByteBuffer.allocate(8).putLong(value).array());
        return this;
    }

    WireWriter bytes(byte[] bytes) {
        out.writeBytes(bytes);
        return this;
    }

    WireWriter uuid(byte[] uuid) {
        return bytes(uuid);
    }

    WireWriter unsignedVarint(int value) {
        while ((value & ~0x7F) != 0) {
            out.write((value & 0x7F) | 0x80);
            value >>>= 7;
        }
        out.write(value);
        return this;
    }

    WireWriter compactString(String text) {
        if (text == null) {
            return unsignedVarint(0);
        }
        byte[] bytes = text.getBytes(StandardCharsets.UTF_8);
        return unsignedVarint(bytes.length + 1).bytes(bytes);
    }

    /** COMPACT_RECORDS. Null and empty are different: null is written as 0, empty as 1. */
    WireWriter compactBytes(byte[] bytes) {
        if (bytes == null) {
            return unsignedVarint(0);
        }
        return unsignedVarint(bytes.length + 1).bytes(bytes);
    }

    <T> WireWriter compactArray(List<T> items, Consumer<T> writeItem) {
        unsignedVarint(items.size() + 1);
        items.forEach(writeItem);
        return this;
    }

    WireWriter compactInt32Array(List<Integer> items) {
        return compactArray(items, this::int32);
    }

    /** An empty set of tagged fields, which ends every flexible-version structure. */
    WireWriter emptyTaggedFields() {
        return unsignedVarint(0);
    }

    byte[] toByteArray() {
        return out.toByteArray();
    }
}
