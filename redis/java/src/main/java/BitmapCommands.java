import java.util.Arrays;
import java.util.List;
import java.util.Locale;
import java.util.Map;

/**
 * Bitmaps aren't a type of their own. They're ordinary strings read and written
 * one bit at a time, and bit 0 is the highest bit of the first byte.
 */
final class BitmapCommands {
    // Real Redis stops at 512MB strings, which is 2^32 bits.
    private static final long MAX_OFFSET = (1L << 32) - 1;

    private final Database db;

    BitmapCommands(Database db) {
        this.db = db;
    }

    void register(Map<String, Commands.Handler> handlers) {
        handlers.put("SETBIT", this::setBit);
        handlers.put("GETBIT", this::getBit);
        handlers.put("STRLEN", (client, args) -> Resp.integer(bytesOf(args.get(1)).length));
        handlers.put("BITCOUNT", this::bitCount);
        handlers.put("BITOP", this::bitOp);
    }

    private byte[] setBit(Client client, List<String> args) {
        String key = args.get(1);
        long offset = parseOffset(args.get(2));
        String bit = args.get(3);
        if (!bit.equals("0") && !bit.equals("1")) {
            throw new CommandError("ERR bit is not an integer or out of range");
        }

        byte[] bytes = bytesOf(key);
        int index = (int) (offset >>> 3);
        if (index >= bytes.length) {
            bytes = Arrays.copyOf(bytes, index + 1); // new bytes come in as zeros
        }
        int mask = 0x80 >>> (offset & 7);
        int previous = (bytes[index] & mask) != 0 ? 1 : 0;
        if (bit.equals("1")) {
            bytes[index] |= (byte) mask;
        } else {
            bytes[index] &= (byte) ~mask;
        }
        db.put(key, Resp.string(bytes));
        return Resp.integer(previous);
    }

    private byte[] getBit(Client client, List<String> args) {
        byte[] bytes = bytesOf(args.get(1));
        long offset = parseOffset(args.get(2));
        int index = (int) (offset >>> 3);
        if (offset >>> 3 >= bytes.length) {
            return Resp.integer(0);
        }
        return Resp.integer((bytes[index] & (0x80 >>> (offset & 7))) != 0 ? 1 : 0);
    }

    private byte[] bitCount(Client client, List<String> args) {
        byte[] bytes = bytesOf(args.get(1));
        int start = 0;
        int end = bytes.length - 1;
        if (args.size() >= 4) {
            // Byte positions, inclusive, and negative ones count back from the end.
            start = clamp(Long.parseLong(args.get(2)), bytes.length);
            end = Math.min(clamp(Long.parseLong(args.get(3)), bytes.length), bytes.length - 1);
        }

        int count = 0;
        for (int i = start; i <= end; i++) {
            count += Integer.bitCount(bytes[i] & 0xFF);
        }
        return Resp.integer(count);
    }

    private byte[] bitOp(Client client, List<String> args) {
        String operation = args.get(1).toUpperCase(Locale.ROOT);
        String destination = args.get(2);
        List<String> sources = args.subList(3, args.size());
        if (sources.isEmpty()) {
            throw new IndexOutOfBoundsException();
        }
        if (operation.equals("NOT") && sources.size() != 1) {
            throw new CommandError("ERR BITOP NOT must be called with a single source key.");
        }

        List<byte[]> inputs = sources.stream().map(this::bytesOf).toList();
        int length = inputs.stream().mapToInt(input -> input.length).max().orElse(0);
        byte[] result = new byte[length];
        for (int i = 0; i < length; i++) {
            // Shorter inputs act as if they were padded out with zero bytes.
            int combined = byteAt(inputs.get(0), i);
            for (byte[] input : inputs.subList(1, inputs.size())) {
                int b = byteAt(input, i);
                combined = switch (operation) {
                    case "AND" -> combined & b;
                    case "OR" -> combined | b;
                    case "XOR" -> combined ^ b;
                    default -> throw new CommandError("ERR syntax error");
                };
            }
            result[i] = (byte) (operation.equals("NOT") ? ~combined : combined);
        }

        if (length == 0) {
            db.remove(destination);
        } else {
            db.put(destination, Resp.string(result));
            db.expireAt(destination, null);
        }
        return Resp.integer(length);
    }

    private byte[] bytesOf(String key) {
        String value = db.get(key, String.class);
        return value == null ? new byte[0] : Resp.bytes(value);
    }

    private static int byteAt(byte[] bytes, int index) {
        return index < bytes.length ? bytes[index] & 0xFF : 0;
    }

    private static int clamp(long index, int length) {
        if (index < 0) {
            index += length;
        }
        return (int) Math.max(0, Math.min(index, Integer.MAX_VALUE));
    }

    private static long parseOffset(String text) {
        try {
            long offset = Long.parseLong(text);
            if (offset >= 0 && offset <= MAX_OFFSET) {
                return offset;
            }
        } catch (NumberFormatException e) {
            // falls through to the error below
        }
        throw new CommandError("ERR bit offset is not an integer or out of range");
    }
}
