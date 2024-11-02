using System.Buffers.Binary;

/// <summary>
/// Kafka's on-disk and on-the-wire RecordBatch format (magic version 2).
/// A log file is just batches one after another, each starting with:
///
///   baseOffset int64, batchLength int32, partitionLeaderEpoch int32, magic int8,
///   crc int32, attributes int16, lastOffsetDelta int32, baseTimestamp int64,
///   maxTimestamp int64, producerId int64, producerEpoch int16, baseSequence int32,
///   recordCount int32, then the records.
///
/// batchLength counts everything after itself, so a batch is batchLength + 12 bytes long.
/// </summary>
static class RecordBatches
{
    private const int BaseOffsetAndLength = 12;
    private const int LastOffsetDeltaPosition = 23;
    private const int RecordsPosition = 61;

    public record Record(byte[]? Key, byte[]? Value);

    public static List<Record> Records(byte[] log)
    {
        var records = new List<Record>();
        int position = 0;
        int batchEnd;
        // Stopping at the first bad batch also covers a half-written one at the end of the file.
        while ((batchEnd = BatchEnd(log, position)) > 0)
        {
            int recordCount = BinaryPrimitives.ReadInt32BigEndian(log.AsSpan(position + RecordsPosition - 4));
            var body = new WireReader(log, position + RecordsPosition, batchEnd - position - RecordsPosition);
            for (int i = 0; i < recordCount; i++)
            {
                records.Add(ReadRecord(body));
            }
            position = batchEnd;
        }
        return records;
    }

    /// <summary>A record: length, attributes, timestamp and offset deltas, key, value, and headers, mostly as varints.</summary>
    private static Record ReadRecord(WireReader reader)
    {
        int length = reader.Varint();
        int end = reader.Position + length;
        reader.Int8(); // attributes
        reader.Varlong(); // timestamp delta
        reader.Varint(); // offset delta
        int keyLength = reader.Varint();
        byte[]? key = keyLength < 0 ? null : reader.Bytes(keyLength);
        int valueLength = reader.Varint();
        byte[]? value = valueLength < 0 ? null : reader.Bytes(valueLength);
        reader.Position = end; // headers, which we don't need
        return new Record(key, value);
    }

    /// <summary>The offset the next appended record will get: one past the last record already in the log.</summary>
    public static long NextOffset(byte[] log)
    {
        long next = 0;
        int position = 0;
        int batchEnd;
        while ((batchEnd = BatchEnd(log, position)) > 0)
        {
            long baseOffset = BinaryPrimitives.ReadInt64BigEndian(log.AsSpan(position));
            int lastOffsetDelta = BinaryPrimitives.ReadInt32BigEndian(log.AsSpan(position + LastOffsetDeltaPosition));
            next = baseOffset + lastOffsetDelta + 1;
            position = batchEnd;
        }
        return next;
    }

    /// <summary>
    /// The batches a fetch from fromOffset should get: skips those that end before it, then
    /// takes whole batches up to maxBytes. With atLeastOne the first batch is taken even if
    /// it is bigger, as Kafka does so a consumer can't get stuck behind one large batch.
    /// </summary>
    public static byte[] From(byte[] log, long fromOffset, int maxBytes, bool atLeastOne)
    {
        int start = -1;
        int end = 0;
        int position = 0;
        int batchEnd;
        while ((batchEnd = BatchEnd(log, position)) > 0)
        {
            long baseOffset = BinaryPrimitives.ReadInt64BigEndian(log.AsSpan(position));
            int lastOffsetDelta = BinaryPrimitives.ReadInt32BigEndian(log.AsSpan(position + LastOffsetDeltaPosition));
            if (baseOffset + lastOffsetDelta >= fromOffset)
            {
                if (start < 0)
                {
                    start = position;
                }
                if (batchEnd - start > maxBytes && !(atLeastOne && end == 0))
                {
                    break;
                }
                end = batchEnd;
            }
            position = batchEnd;
        }
        return start < 0 ? [] : log[start..Math.Max(start, end)];
    }

    /// <summary>True if the bytes are whole batches back to back, with nothing left over.</summary>
    public static bool AreWholeBatches(byte[] batches)
    {
        int position = 0;
        int batchEnd;
        while ((batchEnd = BatchEnd(batches, position)) > 0)
        {
            position = batchEnd;
        }
        return position == batches.Length;
    }

    /// <summary>
    /// Where the batch starting at position ends, or -1 if there isn't a whole batch
    /// there. A batchLength that is too small, negative, or runs past the end counts
    /// as no batch, so loops over a corrupt log stop instead of spinning forever.
    /// </summary>
    private static int BatchEnd(byte[] log, int position)
    {
        if (position + RecordsPosition > log.Length)
        {
            return -1;
        }
        int batchLength = BinaryPrimitives.ReadInt32BigEndian(log.AsSpan(position + 8));
        long batchEnd = (long)position + BaseOffsetAndLength + batchLength;
        return batchLength < RecordsPosition - BaseOffsetAndLength || batchEnd > log.Length ? -1 : (int)batchEnd;
    }

    /// <summary>
    /// Copies the batches with their base offsets moved to start at firstOffset.
    /// The CRC only covers bytes from the attributes onwards, so it stays valid.
    /// </summary>
    public static byte[] WithBaseOffset(byte[] batches, long firstOffset)
    {
        byte[] copy = (byte[])batches.Clone();
        long offset = firstOffset;
        int position = 0;
        int batchEnd;
        while ((batchEnd = BatchEnd(copy, position)) > 0)
        {
            int lastOffsetDelta = BinaryPrimitives.ReadInt32BigEndian(copy.AsSpan(position + LastOffsetDeltaPosition));
            BinaryPrimitives.WriteInt64BigEndian(copy.AsSpan(position), offset);
            offset += lastOffsetDelta + 1;
            position = batchEnd;
        }
        return copy;
    }
}
