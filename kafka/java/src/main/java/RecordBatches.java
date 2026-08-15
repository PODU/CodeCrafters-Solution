import java.nio.ByteBuffer;
import java.util.ArrayList;
import java.util.List;

/**
 * Kafka's on-disk and on-the-wire RecordBatch format (magic version 2).
 * A log file is just batches one after another, each starting with:
 *
 *   baseOffset int64, batchLength int32, partitionLeaderEpoch int32, magic int8,
 *   crc int32, attributes int16, lastOffsetDelta int32, baseTimestamp int64,
 *   maxTimestamp int64, producerId int64, producerEpoch int16, baseSequence int32,
 *   recordCount int32, then the records.
 *
 * batchLength counts everything after itself, so a batch is batchLength + 12 bytes long.
 */
final class RecordBatches {
    private static final int BASE_OFFSET_AND_LENGTH = 12;
    private static final int LAST_OFFSET_DELTA_POSITION = 23;
    private static final int RECORDS_POSITION = 61;

    record Record(byte[] key, byte[] value) { }

    private RecordBatches() { }

    /** Every record in every batch of a log. */
    static List<Record> records(byte[] log) {
        List<Record> records = new ArrayList<>();
        int position = 0;
        while (position + BASE_OFFSET_AND_LENGTH <= log.length) {
            int batchLength = ByteBuffer.wrap(log, position + 8, 4).getInt();
            int batchEnd = position + BASE_OFFSET_AND_LENGTH + batchLength;
            if (batchEnd > log.length) {
                break; // a half-written batch at the end of the file
            }
            int recordCount = new WireReader(log, position + RECORDS_POSITION - 4, 4).int32();
            WireReader body = new WireReader(log, position + RECORDS_POSITION, batchEnd - position - RECORDS_POSITION);
            for (int i = 0; i < recordCount; i++) {
                records.add(readRecord(body));
            }
            position = batchEnd;
        }
        return records;
    }

    /** A record: length, attributes, timestamp and offset deltas, key, value, and headers, mostly as varints. */
    private static Record readRecord(WireReader reader) {
        int length = reader.varint();
        int end = reader.position() + length;
        reader.int8(); // attributes
        reader.varlong(); // timestamp delta
        reader.varint(); // offset delta
        int keyLength = reader.varint();
        byte[] key = keyLength < 0 ? null : reader.bytes(keyLength);
        int valueLength = reader.varint();
        byte[] value = valueLength < 0 ? null : reader.bytes(valueLength);
        reader.position(end); // headers, which we don't need
        return new Record(key, value);
    }

    /** The offset the next appended record will get: one past the last record already in the log. */
    static long nextOffset(byte[] log) {
        ByteBuffer buffer = ByteBuffer.wrap(log);
        long next = 0;
        int position = 0;
        while (position + BASE_OFFSET_AND_LENGTH <= log.length) {
            long baseOffset = buffer.getLong(position);
            int batchLength = buffer.getInt(position + 8);
            int lastOffsetDelta = buffer.getInt(position + LAST_OFFSET_DELTA_POSITION);
            next = baseOffset + lastOffsetDelta + 1;
            position += BASE_OFFSET_AND_LENGTH + batchLength;
        }
        return next;
    }

    /**
     * Copies the batches with their base offsets moved to start at firstOffset.
     * The CRC only covers bytes from the attributes onwards, so it stays valid.
     */
    static byte[] withBaseOffset(byte[] batches, long firstOffset) {
        byte[] copy = batches.clone();
        ByteBuffer buffer = ByteBuffer.wrap(copy);
        long offset = firstOffset;
        int position = 0;
        while (position + BASE_OFFSET_AND_LENGTH <= copy.length) {
            int batchLength = buffer.getInt(position + 8);
            int lastOffsetDelta = buffer.getInt(position + LAST_OFFSET_DELTA_POSITION);
            buffer.putLong(position, offset);
            offset += lastOffsetDelta + 1;
            position += BASE_OFFSET_AND_LENGTH + batchLength;
        }
        return copy;
    }
}
