# frozen_string_literal: true

# Kafka's primitive types. Everything is big-endian. "Compact" types belong to
# the newer flexible versions: their lengths are unsigned varints holding
# length + 1, so 0 can mean null.

class WireError < StandardError; end

# Reads primitives from a binary string, between `position` and `limit`.
class WireReader
  attr_accessor :position

  def initialize(data, position = 0, limit = data.bytesize)
    @data = data.encoding == Encoding::BINARY ? data : data.b
    @position = position
    @limit = limit
  end

  def bytes(count)
    raise WireError, "wanted #{count} bytes at #{@position}, have #{@limit - @position}" if count.negative? || @position + count > @limit

    slice = @data.byteslice(@position, count)
    @position += count
    slice
  end

  def int8 = bytes(1).unpack1("c")
  def int16 = bytes(2).unpack1("s>")
  def int32 = bytes(4).unpack1("l>")
  def int64 = bytes(8).unpack1("q>")
  def uuid = bytes(16)

  # Seven bits per byte, low bits first. The top bit says another byte follows.
  def unsigned_varint
    value = 0
    shift = 0
    loop do
      byte = bytes(1).getbyte(0)
      value |= (byte & 0x7F) << shift
      return value if (byte & 0x80).zero?

      shift += 7
      raise WireError, "varint is too long" if shift > 63
    end
  end

  # Signed varints are zigzag encoded, so small negative numbers stay small: 0, -1, 1, -2...
  def varint
    raw = unsigned_varint
    (raw >> 1) ^ -(raw & 1)
  end
  alias varlong varint

  # The old-style string: an int16 length, -1 for null.
  def nullable_string
    length = int16
    length.negative? ? nil : bytes(length).force_encoding(Encoding::UTF_8)
  end

  def compact_string
    compact_bytes&.force_encoding(Encoding::UTF_8)
  end

  # Number of elements in a compact array, or -1 for a null one.
  def compact_array_length = unsigned_varint - 1

  # COMPACT_RECORDS: raw record batch bytes, possibly null.
  def compact_bytes
    length = unsigned_varint - 1
    length.negative? ? nil : bytes(length)
  end

  # Tagged fields are optional extras. We don't use any, so we just step over them.
  def skip_tagged_fields
    unsigned_varint.times do
      unsigned_varint # tag
      bytes(unsigned_varint)
    end
  end
end

# Writes Kafka's primitive types. The mirror image of WireReader.
class WireWriter
  def initialize
    @out = String.new(encoding: Encoding::BINARY)
  end

  def to_s = @out

  def int8(value) = append([value].pack("c"))
  def bool(value) = int8(value ? 1 : 0)
  def int16(value) = append([value].pack("s>"))
  def int32(value) = append([value].pack("l>"))
  def int64(value) = append([value].pack("q>"))
  def bytes(data) = append(data)
  def uuid(data) = append(data)

  def unsigned_varint(value)
    while value & ~0x7F != 0
      @out << ((value & 0x7F) | 0x80).chr
      value >>= 7
    end
    @out << value.chr
    self
  end

  def compact_string(text)
    text.nil? ? unsigned_varint(0) : compact_bytes(text.b)
  end

  # COMPACT_RECORDS. Null and empty are different: null is written as 0, empty as 1.
  def compact_bytes(data)
    return unsigned_varint(0) if data.nil?

    unsigned_varint(data.bytesize + 1).bytes(data)
  end

  def compact_array(items, &write_item)
    unsigned_varint(items.size + 1)
    items.each(&write_item)
    self
  end

  def compact_int32_array(items)
    compact_array(items) { |item| int32(item) }
  end

  # An empty set of tagged fields, which ends every flexible-version structure.
  def empty_tagged_fields = unsigned_varint(0)

  private

  def append(data)
    @out << data.b
    self
  end
end
