# frozen_string_literal: true

require_relative "database"

# Reads RDB snapshots. Only string values are supported, which covers the
# challenge. The file layout is described at https://rdb.fnordig.de/file_format.html
class Rdb
  class FormatError < StandardError; end

  METADATA = 0xFA
  RESIZE_DB = 0xFB
  EXPIRE_MILLIS = 0xFC
  EXPIRE_SECONDS = 0xFD
  SELECT_DB = 0xFE
  END_OF_FILE = 0xFF
  STRING_VALUE = 0x00

  # A missing file just means we start out empty. Caller holds the database lock.
  def self.load_file(path, db)
    load_bytes(File.binread(path), db) if File.file?(path)
  end

  # Caller holds the database lock.
  def self.load_bytes(data, db)
    new(data).read_into(db)
  end

  def initialize(data)
    @data = data.b
    @position = 0
  end

  def read_into(db)
    raise FormatError, "not an RDB file" unless take(9).start_with?("REDIS")

    expires_at = nil
    while @position < @data.bytesize
      opcode = byte
      case opcode
      when METADATA
        read_string # name
        read_string # value
      when SELECT_DB
        read_length
      when RESIZE_DB
        read_length # how many keys
        read_length # how many of them expire
      when EXPIRE_SECONDS
        expires_at = take(4).unpack1("L<") * 1000
      when EXPIRE_MILLIS
        expires_at = take(8).unpack1("q<")
      when END_OF_FILE
        return # a checksum follows, which we don't bother checking
      when STRING_VALUE
        key = read_string
        value = read_string
        if expires_at.nil? || expires_at > Database.now_ms
          db.put(key, value)
          db.expire_at(key, expires_at)
        end
        expires_at = nil
      else
        raise FormatError, "unsupported RDB value type #{opcode}"
      end
    end
  end

  private

  def take(count)
    raise FormatError, "truncated RDB data" if @position + count > @data.bytesize

    bytes = @data.byteslice(@position, count)
    @position += count
    bytes
  end

  def byte
    take(1).getbyte(0)
  end

  # The top two bits of the first byte say how the length is stored: 6 bits,
  # 14 bits, or a full 4 bytes (big endian). 0b11 means it's not a length at all
  # but one of the special string encodings, which read_string deals with.
  def read_length
    first = byte
    case first >> 6
    when 0 then first & 0x3F
    when 1 then ((first & 0x3F) << 8) | byte
    when 2 then take(4).unpack1("l>")
    else raise FormatError, "expected a length but found encoding #{first & 0x3F}"
    end
  end

  def read_string
    raise FormatError, "truncated RDB data" if @position >= @data.bytesize

    first = @data.getbyte(@position)
    if first >> 6 == 3
      @position += 1
      # Small numbers are stored as little-endian integers rather than text.
      return case first & 0x3F
             when 0 then take(1).unpack1("c").to_s
             when 1 then take(2).unpack1("s<").to_s
             when 2 then take(4).unpack1("l<").to_s
             else raise FormatError, "LZF-compressed strings aren't supported"
             end
    end
    length = read_length
    raise FormatError, "negative string length" if length.negative?

    take(length)
  end
end
