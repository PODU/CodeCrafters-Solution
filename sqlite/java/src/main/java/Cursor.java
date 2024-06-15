/** Reads big-endian numbers and SQLite varints out of a byte array, moving forward as it goes. */
final class Cursor {
    final byte[] data;
    int position;

    Cursor(byte[] data, int position) {
        this.data = data;
        this.position = position;
    }

    int u8() {
        return data[position++] & 0xFF;
    }

    int u16() {
        return (u8() << 8) | u8();
    }

    int u32() {
        return (u16() << 16) | u16();
    }

    /** A signed big-endian integer of 1 to 8 bytes, as used in records. */
    long signed(int bytes) {
        long value = data[position++]; // the first byte keeps its sign
        for (int i = 1; i < bytes; i++) {
            value = (value << 8) | u8();
        }
        return value;
    }

    /**
     * A varint is 1 to 9 bytes. Each of the first eight bytes gives 7 bits and
     * uses its high bit to say "more follows". A ninth byte, if there is one,
     * gives all 8 of its bits.
     */
    long varint() {
        long value = 0;
        for (int i = 0; i < 8; i++) {
            int b = u8();
            value = (value << 7) | (b & 0x7F);
            if ((b & 0x80) == 0) {
                return value;
            }
        }
        return (value << 8) | u8();
    }

    byte[] take(int length) {
        byte[] bytes = new byte[length];
        System.arraycopy(data, position, bytes, 0, length);
        position += length;
        return bytes;
    }
}
