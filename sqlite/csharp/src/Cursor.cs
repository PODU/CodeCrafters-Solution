/// <summary>Reads big-endian numbers and SQLite varints out of a byte array, moving forward as it goes.</summary>
internal sealed class Cursor
{
    public readonly byte[] Data;
    public int Position;

    public Cursor(byte[] data, int position)
    {
        Data = data;
        Position = position;
    }

    public int U8()
    {
        return Data[Position++];
    }

    public int U16()
    {
        return (U8() << 8) | U8();
    }

    public int U32()
    {
        return (U16() << 16) | U16();
    }

    /// <summary>A signed big-endian integer of 1 to 8 bytes, as used in records.</summary>
    public long Signed(int bytes)
    {
        long value = (sbyte)Data[Position++]; // the first byte keeps its sign
        for (int i = 1; i < bytes; i++)
        {
            value = (value << 8) | (uint)U8();
        }
        return value;
    }

    /// <summary>
    /// A varint is 1 to 9 bytes. Each of the first eight bytes gives 7 bits and
    /// uses its high bit to say "more follows". A ninth byte, if there is one,
    /// gives all 8 of its bits.
    /// </summary>
    public long Varint()
    {
        long value = 0;
        for (int i = 0; i < 8; i++)
        {
            int b = U8();
            value = (value << 7) | (long)(b & 0x7F);
            if ((b & 0x80) == 0)
            {
                return value;
            }
        }
        return (value << 8) | (long)U8();
    }

    public byte[] Take(int length)
    {
        byte[] bytes = Data.AsSpan(Position, length).ToArray();
        Position += length;
        return bytes;
    }
}
