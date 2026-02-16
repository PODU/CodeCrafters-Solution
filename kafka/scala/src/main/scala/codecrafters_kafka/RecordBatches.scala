package codecrafters_kafka

import java.nio.ByteBuffer
import scala.collection.mutable.ArrayBuffer

/*
 * RecordBatch v2 (magic 2), same on disk and on the wire. A log is batches back to back:
 *
 *   baseOffset int64, batchLength int32, partitionLeaderEpoch int32, magic int8,
 *   crc int32, attributes int16, lastOffsetDelta int32, baseTimestamp int64,
 *   maxTimestamp int64, producerId int64, producerEpoch int16, baseSequence int32,
 *   recordCount int32, then the records.
 *
 * batchLength counts everything after itself, so a batch is batchLength + 12 bytes.
 */
object RecordBatches:
  private val BaseOffsetAndLength = 12
  private val LastOffsetDeltaPosition = 23
  private val RecordsPosition = 61

  final case class Record(key: Option[Array[Byte]], value: Option[Array[Byte]])

  def records(log: Array[Byte]): Vector[Record] =
    val out = ArrayBuffer.empty[Record]
    val buffer = ByteBuffer.wrap(log)
    var position = 0
    var complete = true
    while complete && position + BaseOffsetAndLength <= log.length do
      val batchEnd = position + BaseOffsetAndLength + buffer.getInt(position + 8)
      if batchEnd > log.length then complete = false // a half-written batch at the end of the file
      else
        val recordCount = buffer.getInt(position + RecordsPosition - 4)
        val body = WireReader(log, position + RecordsPosition, batchEnd - position - RecordsPosition)
        for _ <- 0 until recordCount do out += readRecord(body)
        position = batchEnd
    out.toVector

  // length, attributes, timestamp delta, offset delta, key, value, headers (mostly varints)
  private def readRecord(reader: WireReader): Record =
    val length = reader.varint()
    val end = reader.position + length
    reader.int8() // attributes
    reader.varlong() // timestamp delta
    reader.varint() // offset delta
    val keyLength = reader.varint()
    val key = Option.when(keyLength >= 0)(reader.bytes(keyLength))
    val valueLength = reader.varint()
    val value = Option.when(valueLength >= 0)(reader.bytes(valueLength))
    reader.position = end // headers, which we don't need
    Record(key, value)

  // One past the last offset in the log.
  def nextOffset(log: Array[Byte]): Long =
    val buffer = ByteBuffer.wrap(log)
    var next = 0L
    var position = 0
    while position + BaseOffsetAndLength <= log.length do
      next = buffer.getLong(position) + buffer.getInt(position + LastOffsetDeltaPosition) + 1
      position += BaseOffsetAndLength + buffer.getInt(position + 8)
    next

  // The CRC only covers attributes onwards, so rewriting baseOffset keeps it valid.
  def withBaseOffset(batches: Array[Byte], firstOffset: Long): Array[Byte] =
    val copy = batches.clone()
    val buffer = ByteBuffer.wrap(copy)
    var offset = firstOffset
    var position = 0
    while position + BaseOffsetAndLength <= copy.length do
      val batchLength = buffer.getInt(position + 8)
      val lastOffsetDelta = buffer.getInt(position + LastOffsetDeltaPosition)
      buffer.putLong(position, offset)
      offset += lastOffsetDelta + 1
      position += BaseOffsetAndLength + batchLength
    copy
