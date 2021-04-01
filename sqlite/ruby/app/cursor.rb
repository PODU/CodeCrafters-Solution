# frozen_string_literal: true

# Reads big-endian numbers and SQLite varints out of a binary string, moving forward as it goes.
class Cursor
  attr_reader :data
  attr_accessor :position

  def initialize(data, position)
    @data = data
    @position = position
  end

  def u8
    byte = @data.getbyte(@position)
    @position += 1
    byte
  end

  def u16 = (u8 << 8) | u8

  def u32 = (u16 << 16) | u16

  # A signed big-endian integer of 1 to 8 bytes, as used in records.
  def signed(bytes)
    value = u8
    value -= 0x100 if value >= 0x80 # the first byte keeps its sign
    (bytes - 1).times { value = (value << 8) | u8 }
    value
  end

  # A varint is 1 to 9 bytes. Each of the first eight bytes gives 7 bits and
  # uses its high bit to say "more follows". A ninth byte, if there is one,
  # gives all 8 of its bits.
  def varint
    value = 0
    8.times do
      byte = u8
      value = (value << 7) | (byte & 0x7F)
      return value if byte < 0x80
    end
    value = (value << 8) | u8
    # That's 64 bits, and the top one is the sign, as in a C int64.
    value >= 1 << 63 ? value - (1 << 64) : value
  end

  def take(length)
    bytes = @data.byteslice(@position, length)
    @position += length
    bytes
  end
end
