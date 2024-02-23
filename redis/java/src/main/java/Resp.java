import java.io.ByteArrayOutputStream;
import java.nio.charset.StandardCharsets;
import java.util.Collection;
import java.util.List;

/**
 * Builds replies in the Redis wire format.
 *
 * Strings in this server are Latin-1, where every char is exactly one byte.
 * Clients can send any bytes at all, and this way they come back out untouched.
 */
final class Resp {
    static final byte[] OK = simple("OK");
    static final byte[] NULL_BULK = bytes("$-1\r\n");
    static final byte[] NULL_ARRAY = bytes("*-1\r\n");
    static final byte[] EMPTY_ARRAY = bytes("*0\r\n");

    private Resp() { }

    static byte[] simple(String text) {
        return bytes("+" + text + "\r\n");
    }

    static byte[] error(String message) {
        return bytes("-" + message + "\r\n");
    }

    static byte[] integer(long value) {
        return bytes(":" + value + "\r\n");
    }

    static byte[] bulk(String text) {
        return text == null ? NULL_BULK : bytes("$" + text.length() + "\r\n" + text + "\r\n");
    }

    static byte[] array(List<byte[]> items) {
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        out.writeBytes(bytes("*" + items.size() + "\r\n"));
        items.forEach(out::writeBytes);
        return out.toByteArray();
    }

    /** An array of bulk strings. That's also exactly how a command looks on the wire. */
    static byte[] bulkArray(Collection<String> items) {
        return array(items.stream().map(Resp::bulk).toList());
    }

    static byte[] concat(byte[]... parts) {
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        for (byte[] part : parts) {
            out.writeBytes(part);
        }
        return out.toByteArray();
    }

    static boolean isError(byte[] reply) {
        return reply != null && reply.length > 0 && reply[0] == '-';
    }

    static byte[] bytes(String text) {
        return text.getBytes(StandardCharsets.ISO_8859_1);
    }

    static String string(byte[] bytes) {
        return new String(bytes, StandardCharsets.ISO_8859_1);
    }
}
