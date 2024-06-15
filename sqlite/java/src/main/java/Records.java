import java.nio.charset.Charset;
import java.util.ArrayList;
import java.util.List;

/**
 * The record format, which is how SQLite stores a row: a header listing each
 * column's "serial type", then the column values back to back.
 * https://www.sqlite.org/fileformat.html#record_format
 *
 * Values come back as null, Long, Double, String or byte[].
 */
final class Records {
    private Records() { }

    static List<Object> decode(byte[] payload, Charset textEncoding) {
        Cursor header = new Cursor(payload, 0);
        int headerSize = (int) header.varint(); // this count includes the varint itself
        List<Long> serialTypes = new ArrayList<>();
        while (header.position < headerSize) {
            serialTypes.add(header.varint());
        }

        Cursor body = new Cursor(payload, headerSize);
        List<Object> values = new ArrayList<>(serialTypes.size());
        for (long serialType : serialTypes) {
            values.add(readValue(body, serialType, textEncoding));
        }
        return values;
    }

    private static Object readValue(Cursor body, long serialType, Charset textEncoding) {
        return switch ((int) Math.min(serialType, 12)) {
            case 0 -> null;
            case 1 -> body.signed(1);
            case 2 -> body.signed(2);
            case 3 -> body.signed(3);
            case 4 -> body.signed(4);
            case 5 -> body.signed(6);
            case 6 -> body.signed(8);
            case 7 -> Double.longBitsToDouble(body.signed(8));
            case 8 -> 0L; // the constants 0 and 1 take no space in the body at all
            case 9 -> 1L;
            case 10, 11 -> throw new IllegalStateException("reserved serial type " + serialType);
            default -> {
                // From 12 up: even numbers are blobs, odd numbers are text.
                if (serialType % 2 == 0) {
                    yield body.take((int) ((serialType - 12) / 2));
                }
                yield new String(body.take((int) ((serialType - 13) / 2)), textEncoding);
            }
        };
    }
}
