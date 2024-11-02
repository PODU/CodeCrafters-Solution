using System.Buffers.Binary;
using System.Text;

/// <summary>
/// Reads Kafka's primitive types from a byte array. Everything is big-endian.
/// "Compact" types belong to the newer flexible versions: their lengths are
/// unsigned varints holding length + 1, so 0 can mean null.
/// </summary>
sealed class WireReader
{
    private readonly byte[] _data;
    private readonly int _end;

    public WireReader(byte[] data) : this(data, 0, data.Length) { }

    public WireReader(byte[] data, int offset, int length)
    {
        _data = data;
        Position = offset;
        _end = offset + length;
    }

    public int Position { get; set; }

    public int Remaining => _end - Position;

    private ReadOnlySpan<byte> Take(int count)
    {
        if (count < 0 || count > Remaining)
        {
            throw new InvalidDataException($"wanted {count} bytes, only {Remaining} left");
        }
        var span = new ReadOnlySpan<byte>(_data, Position, count);
        Position += count;
        return span;
    }

    public sbyte Int8() => (sbyte)Take(1)[0];

    public short Int16() => BinaryPrimitives.ReadInt16BigEndian(Take(2));

    public int Int32() => BinaryPrimitives.ReadInt32BigEndian(Take(4));

    public long Int64() => BinaryPrimitives.ReadInt64BigEndian(Take(8));

    public byte[] Uuid() => Bytes(16);

    public byte[] Bytes(int count) => Take(count).ToArray();

    /// <summary>Seven bits per byte, low bits first. The top bit says another byte follows.</summary>
    public int UnsignedVarint() => (int)UnsignedVarlong();

    private ulong UnsignedVarlong()
    {
        ulong value = 0;
        for (int shift = 0; shift < 64; shift += 7)
        {
            byte b = Take(1)[0];
            value |= (ulong)(b & 0x7F) << shift;
            if ((b & 0x80) == 0)
            {
                return value;
            }
        }
        throw new InvalidDataException("varint is too long");
    }

    /// <summary>Signed varints are zigzag encoded, so small negative numbers stay small: 0, -1, 1, -2...</summary>
    public int Varint()
    {
        uint raw = (uint)UnsignedVarlong();
        return (int)(raw >> 1) ^ -(int)(raw & 1);
    }

    public long Varlong()
    {
        ulong raw = UnsignedVarlong();
        return (long)(raw >> 1) ^ -(long)(raw & 1);
    }

    /// <summary>The old-style string: an int16 length, -1 for null.</summary>
    public string? NullableString()
    {
        short length = Int16();
        return length < 0 ? null : Encoding.UTF8.GetString(Take(length));
    }

    public string? CompactString()
    {
        int length = UnsignedVarint() - 1;
        return length < 0 ? null : Encoding.UTF8.GetString(Take(length));
    }

    /// <summary>Number of elements in a compact array, or -1 for a null one.</summary>
    public int CompactArrayLength() => UnsignedVarint() - 1;

    /// <summary>COMPACT_RECORDS: raw record batch bytes, possibly null.</summary>
    public byte[]? CompactBytes()
    {
        int length = UnsignedVarint() - 1;
        return length < 0 ? null : Bytes(length);
    }

    /// <summary>Tagged fields are optional extras. We don't use any, so we just step over them.</summary>
    public void SkipTaggedFields()
    {
        int count = UnsignedVarint();
        for (int i = 0; i < count; i++)
        {
            UnsignedVarint(); // tag
            Take(UnsignedVarint());
        }
    }
}
