import java.io.ByteArrayOutputStream;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import java.util.TreeMap;

/**
 * Bencode, the format torrent files and trackers use. Decoded values are:
 *   strings      -> byte[] (they're often binary, like piece hashes)
 *   integers     -> Long
 *   lists        -> List<Object>
 *   dictionaries -> TreeMap<String, Object>, keys in Latin-1 so every byte survives
 *
 * Dictionaries are sorted maps, so re-encoding gives back the exact bytes. The
 * info hash depends on that.
 */
final class Bencode {
    private final byte[] data;
    private int position;

    private Bencode(byte[] data, int position) {
        this.data = data;
        this.position = position;
    }

    static Object decode(byte[] data) {
        Bencode decoder = new Bencode(data, 0);
        Object value = decoder.next();
        if (decoder.position != data.length) {
            throw new IllegalArgumentException("trailing data after bencoded value at byte " + decoder.position);
        }
        return value;
    }

    /** Decodes one value from the start, and reports where it ended. Some messages have raw bytes after it. */
    static Object decodePrefix(byte[] data, int[] end) {
        Bencode decoder = new Bencode(data, 0);
        Object value = decoder.next();
        end[0] = decoder.position;
        return value;
    }

    private Object next() {
        if (position >= data.length) {
            throw new IllegalArgumentException("unexpected end of bencoded data");
        }
        byte type = data[position];
        if (type == 'i') {
            position++;
            return Long.parseLong(readUntil('e'));
        }
        if (type == 'l') {
            position++;
            List<Object> list = new ArrayList<>();
            while (data[position] != 'e') {
                list.add(next());
            }
            position++;
            return list;
        }
        if (type == 'd') {
            position++;
            Map<String, Object> dictionary = new TreeMap<>();
            while (data[position] != 'e') {
                String key = new String((byte[]) next(), StandardCharsets.ISO_8859_1);
                dictionary.put(key, next());
            }
            position++;
            return dictionary;
        }
        if (type >= '0' && type <= '9') {
            int length = Integer.parseInt(readUntil(':'));
            if (position + length > data.length) {
                throw new IllegalArgumentException("string runs past the end of the data");
            }
            byte[] string = new byte[length];
            System.arraycopy(data, position, string, 0, length);
            position += length;
            return string;
        }
        throw new IllegalArgumentException("unexpected byte '" + (char) type + "' at position " + position);
    }

    private String readUntil(char terminator) {
        int start = position;
        while (data[position] != terminator) {
            position++;
        }
        return new String(data, start, position++ - start, StandardCharsets.US_ASCII);
    }

    static byte[] encode(Object value) {
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        write(value, out);
        return out.toByteArray();
    }

    private static void write(Object value, ByteArrayOutputStream out) {
        switch (value) {
            case byte[] bytes -> {
                out.writeBytes((bytes.length + ":").getBytes(StandardCharsets.US_ASCII));
                out.writeBytes(bytes);
            }
            case String text -> write(text.getBytes(StandardCharsets.ISO_8859_1), out);
            case Long number -> out.writeBytes(("i" + number + "e").getBytes(StandardCharsets.US_ASCII));
            case Integer number -> write((long) number, out);
            case List<?> list -> {
                out.write('l');
                list.forEach(item -> write(item, out));
                out.write('e');
            }
            case Map<?, ?> map -> {
                out.write('d');
                // Bencode wants keys in byte order. A TreeMap of Latin-1 strings already is.
                new TreeMap<>(map).forEach((key, item) -> {
                    write((String) key, out);
                    write(item, out);
                });
                out.write('e');
            }
            default -> throw new IllegalArgumentException("can't bencode a " + value.getClass().getSimpleName());
        }
    }
}
