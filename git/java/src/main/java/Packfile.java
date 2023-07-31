import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.HashMap;
import java.util.HexFormat;
import java.util.List;
import java.util.Map;
import java.util.zip.DataFormatException;
import java.util.zip.Inflater;

/**
 * Unpacks a packfile into loose objects. A pack is "PACK", a version, an object
 * count, then the objects. Each one is either a whole object, or a delta: a
 * recipe for building it from another object in the pack.
 * See https://git-scm.com/docs/gitformat-pack
 */
final class Packfile {
    private static final String[] TYPE_NAMES = {null, "commit", "tree", "blob", "tag"};
    private static final int OFS_DELTA = 6; // the base is given as a distance back in the pack
    private static final int REF_DELTA = 7; // the base is given by its hash

    private record Resolved(String type, byte[] content) { }

    private record PendingDelta(int offset, String baseHash, int baseOffset, byte[] delta) { }

    private final byte[] pack;
    private int position;

    private Packfile(byte[] pack) {
        this.pack = pack;
    }

    /** Writes every object in the pack to the repository. Returns how many there were. */
    static int unpackInto(byte[] pack, Repository repository) throws IOException {
        return new Packfile(pack).unpack(repository);
    }

    private int unpack(Repository repository) throws IOException {
        if (pack.length < 12 || !new String(pack, 0, 4, StandardCharsets.US_ASCII).equals("PACK")) {
            throw new IOException("server didn't send a packfile");
        }
        int count = ByteBuffer.wrap(pack, 8, 4).getInt();
        position = 12;

        Map<Integer, Resolved> byOffset = new HashMap<>();
        Map<String, Resolved> byHash = new HashMap<>();
        List<PendingDelta> pending = new ArrayList<>();

        for (int i = 0; i < count; i++) {
            int offset = position;
            int first = pack[position++] & 0xFF;
            int type = (first >> 4) & 0x07;
            // The size is a varint whose first 4 bits share a byte with the type.
            long size = first & 0x0F;
            int shift = 4;
            int b = first;
            while ((b & 0x80) != 0) {
                b = pack[position++] & 0xFF;
                size |= (long) (b & 0x7F) << shift;
                shift += 7;
            }

            if (type == OFS_DELTA) {
                int baseOffset = offset - (int) readOffsetDistance();
                pending.add(new PendingDelta(offset, null, baseOffset, inflate((int) size)));
            } else if (type == REF_DELTA) {
                String baseHash = HexFormat.of().formatHex(Arrays.copyOfRange(pack, position, position + 20));
                position += 20;
                pending.add(new PendingDelta(offset, baseHash, -1, inflate((int) size)));
            } else if (type >= 1 && type <= 4) {
                Resolved object = new Resolved(TYPE_NAMES[type], inflate((int) size));
                byOffset.put(offset, object);
                byHash.put(repository.write(object.type(), object.content()), object);
            } else {
                throw new IOException("unknown object type " + type + " in pack");
            }
        }

        // A delta's base may itself be a delta, so keep going until nothing more can be resolved.
        while (!pending.isEmpty()) {
            List<PendingDelta> waiting = new ArrayList<>();
            for (PendingDelta delta : pending) {
                Resolved base = delta.baseHash() != null ? byHash.get(delta.baseHash()) : byOffset.get(delta.baseOffset());
                if (base == null && delta.baseHash() != null) {
                    base = fromRepository(repository, delta.baseHash());
                }
                if (base == null) {
                    waiting.add(delta);
                    continue;
                }
                Resolved object = new Resolved(base.type(), applyDelta(base.content(), delta.delta()));
                byOffset.put(delta.offset(), object);
                byHash.put(repository.write(object.type(), object.content()), object);
            }
            if (waiting.size() == pending.size()) {
                throw new IOException(waiting.size() + " delta(s) in the pack have no base object");
            }
            pending = waiting;
        }
        return count;
    }

    private static Resolved fromRepository(Repository repository, String hash) {
        try {
            Repository.GitObject object = repository.read(hash);
            return new Resolved(object.type(), object.content());
        } catch (IOException e) {
            return null;
        }
    }

    /**
     * The OFS_DELTA distance has its own varint flavour: each continuation adds
     * one before shifting, so that no two encodings mean the same number.
     */
    private long readOffsetDistance() {
        int b = pack[position++] & 0xFF;
        long distance = b & 0x7F;
        while ((b & 0x80) != 0) {
            b = pack[position++] & 0xFF;
            distance = ((distance + 1) << 7) | (b & 0x7F);
        }
        return distance;
    }

    /** Inflates the zlib stream at the current position, and moves past exactly the bytes it used. */
    private byte[] inflate(int expectedSize) throws IOException {
        Inflater inflater = new Inflater();
        inflater.setInput(pack, position, pack.length - position);
        byte[] output = new byte[expectedSize];
        try {
            int filled = 0;
            while (!inflater.finished()) {
                int count = inflater.inflate(output, filled, output.length - filled);
                if (count == 0 && (inflater.needsInput() || inflater.needsDictionary())) {
                    throw new IOException("pack ended in the middle of an object");
                }
                filled += count;
                if (filled == output.length && !inflater.finished()) {
                    // The data is all here, but zlib still has its end marker to read. Let it.
                    inflater.inflate(new byte[1]);
                }
            }
            position += (int) inflater.getBytesRead();
        } catch (DataFormatException e) {
            throw new IOException("corrupt object in pack", e);
        } finally {
            inflater.end();
        }
        return output;
    }

    /**
     * A delta starts with the base's size and the result's size, then a list of
     * instructions: copy a range out of the base, or insert new bytes taken from the delta itself.
     */
    static byte[] applyDelta(byte[] base, byte[] delta) throws IOException {
        int[] cursor = {0};
        long baseSize = readSize(delta, cursor);
        long resultSize = readSize(delta, cursor);
        if (baseSize != base.length) {
            throw new IOException("delta expects a base of " + baseSize + " bytes, got " + base.length);
        }

        ByteArrayOutputStream result = new ByteArrayOutputStream((int) resultSize);
        int i = cursor[0];
        while (i < delta.length) {
            int instruction = delta[i++] & 0xFF;
            if ((instruction & 0x80) != 0) {
                // Copy. The low 4 bits say which offset bytes follow, the next 3 which size bytes.
                int offset = 0;
                int size = 0;
                for (int bit = 0; bit < 4; bit++) {
                    if ((instruction & (1 << bit)) != 0) {
                        offset |= (delta[i++] & 0xFF) << (8 * bit);
                    }
                }
                for (int bit = 0; bit < 3; bit++) {
                    if ((instruction & (1 << (4 + bit))) != 0) {
                        size |= (delta[i++] & 0xFF) << (8 * bit);
                    }
                }
                if (size == 0) {
                    size = 0x10000; // zero means 64 KiB, the one size that doesn't fit in the bits
                }
                result.write(base, offset, size);
            } else if (instruction != 0) {
                // Insert the next `instruction` bytes of the delta as they are.
                result.write(delta, i, instruction);
                i += instruction;
            } else {
                throw new IOException("delta contains a reserved zero instruction");
            }
        }
        if (result.size() != resultSize) {
            throw new IOException("delta produced " + result.size() + " bytes, expected " + resultSize);
        }
        return result.toByteArray();
    }

    /** A plain little-endian varint, as used for the two sizes at the start of a delta. */
    private static long readSize(byte[] data, int[] cursor) {
        long value = 0;
        int shift = 0;
        int b;
        do {
            b = data[cursor[0]++] & 0xFF;
            value |= (long) (b & 0x7F) << shift;
            shift += 7;
        } while ((b & 0x80) != 0);
        return value;
    }
}
