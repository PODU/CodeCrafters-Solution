# frozen_string_literal: true

require_relative "errors"
require_relative "numbers"
require_relative "resp"

# Bitmaps aren't a type of their own. They're ordinary strings read and written
# one bit at a time, and bit 0 is the highest bit of the first byte.
class BitmapCommands
  # Real Redis stops at 512MB strings, which is 2^32 bits.
  MAX_OFFSET = (1 << 32) - 1

  def initialize(db)
    @db = db
  end

  def register(handlers)
    handlers["SETBIT"] = method(:set_bit)
    handlers["GETBIT"] = method(:get_bit)
    handlers["STRLEN"] = ->(_client, args) { Resp.integer(bytes_of(args.fetch(1)).bytesize) }
    handlers["BITCOUNT"] = method(:bit_count)
    handlers["BITOP"] = method(:bit_op)
  end

  private

  def set_bit(_client, args)
    key = args.fetch(1)
    offset = parse_offset(args.fetch(2))
    bit = args.fetch(3)
    raise CommandError, "ERR bit is not an integer or out of range" unless bit == "0" || bit == "1"

    bytes = bytes_of(key).b # .b always copies, so the stored value is never changed in place
    index = offset >> 3
    bytes << ("\x00".b * (index + 1 - bytes.bytesize)) if index >= bytes.bytesize # new bytes are zeros
    mask = 0x80 >> (offset & 7)
    current = bytes.getbyte(index)
    previous = (current & mask).zero? ? 0 : 1
    bytes.setbyte(index, bit == "1" ? (current | mask) : (current & ~mask & 0xFF))
    @db.put(key, bytes)
    Resp.integer(previous)
  end

  def get_bit(_client, args)
    bytes = bytes_of(args.fetch(1))
    offset = parse_offset(args.fetch(2))
    index = offset >> 3
    return Resp.integer(0) if index >= bytes.bytesize

    Resp.integer((bytes.getbyte(index) & (0x80 >> (offset & 7))).zero? ? 0 : 1)
  end

  def bit_count(_client, args)
    bytes = bytes_of(args.fetch(1))
    start = 0
    stop = bytes.bytesize - 1
    if args.size >= 4
      # Byte positions, inclusive, and negative ones count back from the end.
      start = clamp(Numbers.parse_long(args[2]), bytes.bytesize)
      stop = [clamp(Numbers.parse_long(args[3]), bytes.bytesize), bytes.bytesize - 1].min
    end
    return Resp.integer(0) if start > stop

    Resp.integer(bytes.byteslice(start, stop - start + 1).unpack1("B*").count("1"))
  end

  def bit_op(_client, args)
    operation = args.fetch(1).upcase
    destination = args.fetch(2)
    sources = args.drop(3)
    raise WrongArity if sources.empty?
    if operation == "NOT" && sources.size != 1
      raise CommandError, "ERR BITOP NOT must be called with a single source key."
    end

    inputs = sources.map { |source| bytes_of(source) }
    length = inputs.map(&:bytesize).max || 0
    result = Array.new(length) do |i|
      # Shorter inputs act as if they were padded out with zero bytes.
      combined = byte_at(inputs[0], i)
      inputs.drop(1).each do |input|
        b = byte_at(input, i)
        combined =
          case operation
          when "AND" then combined & b
          when "OR" then combined | b
          when "XOR" then combined ^ b
          else raise CommandError, "ERR syntax error"
          end
      end
      operation == "NOT" ? (~combined & 0xFF) : combined
    end

    if length.zero?
      @db.remove(destination)
    else
      @db.put(destination, result.pack("C*"))
      @db.expire_at(destination, nil)
    end
    Resp.integer(length)
  end

  def bytes_of(key)
    @db.get_typed(key, String) || "".b
  end

  def byte_at(bytes, index)
    index < bytes.bytesize ? bytes.getbyte(index) : 0
  end

  def clamp(index, length)
    index += length if index.negative?
    index.clamp(0, Numbers::INT_MAX)
  end

  def parse_offset(text)
    offset = Numbers.parse_long(text)
    return offset if offset >= 0 && offset <= MAX_OFFSET

    raise CommandError, "ERR bit offset is not an integer or out of range"
  rescue NotAnInteger
    raise CommandError, "ERR bit offset is not an integer or out of range"
  end
end
