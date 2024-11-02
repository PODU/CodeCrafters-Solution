using System.Buffers.Binary;
using System.Text;

/// <summary>Writes Kafka's primitive types. The mirror image of WireReader.</summary>
sealed class WireWriter
{
    private readonly MemoryStream _out = new();

    public WireWriter Int8(int value)
    {
        _out.WriteByte((byte)value);
        return this;
    }

    public WireWriter Bool(bool value) => Int8(value ? 1 : 0);

    public WireWriter Int16(int value)
    {
        Span<byte> buffer = stackalloc byte[2];
        BinaryPrimitives.WriteInt16BigEndian(buffer, (short)value);
        _out.Write(buffer);
        return this;
    }

    public WireWriter Int32(int value)
    {
        Span<byte> buffer = stackalloc byte[4];
        BinaryPrimitives.WriteInt32BigEndian(buffer, value);
        _out.Write(buffer);
        return this;
    }

    public WireWriter Int64(long value)
    {
        Span<byte> buffer = stackalloc byte[8];
        BinaryPrimitives.WriteInt64BigEndian(buffer, value);
        _out.Write(buffer);
        return this;
    }

    public WireWriter Bytes(byte[] bytes)
    {
        _out.Write(bytes);
        return this;
    }

    public WireWriter Uuid(byte[] uuid) => Bytes(uuid);

    public WireWriter UnsignedVarint(int value)
    {
        uint v = (uint)value;
        while ((v & ~0x7Fu) != 0)
        {
            _out.WriteByte((byte)((v & 0x7F) | 0x80));
            v >>= 7;
        }
        _out.WriteByte((byte)v);
        return this;
    }

    public WireWriter CompactString(string? text)
    {
        if (text == null)
        {
            return UnsignedVarint(0);
        }
        byte[] bytes = Encoding.UTF8.GetBytes(text);
        return UnsignedVarint(bytes.Length + 1).Bytes(bytes);
    }

    /// <summary>COMPACT_RECORDS. Null and empty are different: null is written as 0, empty as 1.</summary>
    public WireWriter CompactBytes(byte[]? bytes) =>
        bytes == null ? UnsignedVarint(0) : UnsignedVarint(bytes.Length + 1).Bytes(bytes);

    public WireWriter CompactArray<T>(IReadOnlyCollection<T> items, Action<T> write)
    {
        UnsignedVarint(items.Count + 1);
        foreach (T item in items)
        {
            write(item);
        }
        return this;
    }

    public WireWriter CompactInt32Array(IReadOnlyCollection<int> items) => CompactArray(items, i => Int32(i));

    /// <summary>An empty set of tagged fields, which ends every flexible-version structure.</summary>
    public WireWriter EmptyTaggedFields() => UnsignedVarint(0);

    public byte[] ToArray() => _out.ToArray();
}
