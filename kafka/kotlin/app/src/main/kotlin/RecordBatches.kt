import java.nio.ByteBuffer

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
object RecordBatches {
    private const val BASE_OFFSET_AND_LENGTH = 12
    private const val LAST_OFFSET_DELTA_POSITION = 23
    private const val RECORDS_POSITION = 61

    class Record(val key: ByteArray?, val value: ByteArray?)

    /** Every record in every batch of a log. */
    fun records(log: ByteArray): List<Record> {
        val records = mutableListOf<Record>()
        val buffer = ByteBuffer.wrap(log)
        var position = 0
        while (position + BASE_OFFSET_AND_LENGTH <= log.size) {
            val batchEnd = position + BASE_OFFSET_AND_LENGTH + buffer.getInt(position + 8)
            if (batchEnd > log.size) break // a half-written batch at the end of the file
            val recordCount = buffer.getInt(position + RECORDS_POSITION - 4)
            val body = WireReader(log, position + RECORDS_POSITION, batchEnd - position - RECORDS_POSITION)
            repeat(recordCount) { records += readRecord(body) }
            position = batchEnd
        }
        return records
    }

    /** A record: length, attributes, timestamp and offset deltas, key, value, and headers, mostly as varints. */
    private fun readRecord(reader: WireReader): Record {
        val length = reader.varint()
        val end = reader.position + length
        reader.int8() // attributes
        reader.varlong() // timestamp delta
        reader.varint() // offset delta
        val keyLength = reader.varint()
        val key = if (keyLength < 0) null else reader.bytes(keyLength)
        val valueLength = reader.varint()
        val value = if (valueLength < 0) null else reader.bytes(valueLength)
        reader.position = end // headers, which we don't need
        return Record(key, value)
    }

    /** The offset the next appended record will get: one past the last record already in the log. */
    fun nextOffset(log: ByteArray): Long {
        val buffer = ByteBuffer.wrap(log)
        var next = 0L
        var position = 0
        while (position + BASE_OFFSET_AND_LENGTH <= log.size) {
            next = buffer.getLong(position) + buffer.getInt(position + LAST_OFFSET_DELTA_POSITION) + 1
            position += BASE_OFFSET_AND_LENGTH + buffer.getInt(position + 8)
        }
        return next
    }

    /**
     * Copies the batches with their base offsets moved to start at firstOffset.
     * The CRC only covers bytes from the attributes onwards, so it stays valid.
     */
    fun withBaseOffset(batches: ByteArray, firstOffset: Long): ByteArray {
        val copy = batches.copyOf()
        val buffer = ByteBuffer.wrap(copy)
        var offset = firstOffset
        var position = 0
        while (position + BASE_OFFSET_AND_LENGTH <= copy.size) {
            val batchLength = buffer.getInt(position + 8)
            val lastOffsetDelta = buffer.getInt(position + LAST_OFFSET_DELTA_POSITION)
            buffer.putLong(position, offset)
            offset += lastOffsetDelta + 1
            position += BASE_OFFSET_AND_LENGTH + batchLength
        }
        return copy
    }
}
