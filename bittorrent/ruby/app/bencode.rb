# frozen_string_literal: true

# Bencode, the format torrent files and trackers use. Decoded values are:
#   strings      -> binary (ASCII-8BIT) String, since they're often binary, like piece hashes
#   integers     -> Integer
#   lists        -> Array
#   dictionaries -> Hash with binary String keys, sorted by key
#
# Encoding writes dictionary keys in byte order, so re-encoding a decoded value
# gives back the exact bytes. The info hash depends on that.
class Bencode
  INTEGER = /\A-?\d+\z/
  LENGTH = /\A\d+\z/

  def self.decode(data)
    decoder = new(data)
    value = decoder.next_value
    if decoder.position != decoder.size
      raise ArgumentError, "trailing data after bencoded value at byte #{decoder.position}"
    end

    value
  end

  # Decodes one value from the start, and returns it with where it ended. Some
  # messages have raw bytes after it.
  def self.decode_prefix(data)
    decoder = new(data)
    [decoder.next_value, decoder.position]
  end

  attr_reader :position

  def initialize(data)
    @data = data.b
    @position = 0
  end

  def size
    @data.bytesize
  end

  def next_value
    type = @data.getbyte(@position)
    raise ArgumentError, "unexpected end of bencoded data" if type.nil?

    case type
    when 0x69 # 'i'
      @position += 1
      parse_number(read_until("e"), INTEGER)
    when 0x6C # 'l'
      @position += 1
      list = []
      list << next_value until @data.getbyte(@position) == 0x65 # 'e'
      @position += 1
      list
    when 0x64 # 'd'
      @position += 1
      dictionary = {}
      until @data.getbyte(@position) == 0x65
        key = next_value
        raise ArgumentError, "dictionary key at byte #{@position} isn't a string" unless key.is_a?(String)

        dictionary[key] = next_value
      end
      @position += 1
      dictionary.sort_by { |key, _| key }.to_h
    when 0x30..0x39 # '0'..'9'
      length = parse_number(read_until(":"), LENGTH)
      raise ArgumentError, "string runs past the end of the data" if @position + length > size

      string = @data.byteslice(@position, length)
      @position += length
      string
    else
      raise ArgumentError, "unexpected byte '#{type.chr}' at position #{@position}"
    end
  end

  def self.encode(value)
    write(value, String.new(encoding: Encoding::BINARY))
  end

  # Everything appended is binary first, so the output never changes encoding.
  def self.write(value, out)
    case value
    when String
      bytes = value.b
      out << "#{bytes.bytesize}:".b << bytes
    when Symbol
      write(value.to_s, out)
    when Integer
      out << "i#{value}e".b
    when Array
      out << "l".b
      value.each { |item| write(item, out) }
      out << "e".b
    when Hash
      out << "d".b
      # Bencode wants keys in byte order, and binary strings compare byte by byte.
      value.map { |key, item| [key.to_s.b, item] }.sort_by(&:first).each do |key, item|
        write(key, out)
        write(item, out)
      end
      out << "e".b
    else
      raise ArgumentError, "can't bencode a #{value.class}"
    end
    out
  end
  private_class_method :write

  private

  def read_until(terminator)
    finish = @data.index(terminator, @position)
    raise ArgumentError, "unexpected end of bencoded data" if finish.nil?

    text = @data.byteslice(@position, finish - @position)
    @position = finish + 1
    text
  end

  def parse_number(text, format)
    raise ArgumentError, "bad number '#{text}' in bencoded data" unless format.match?(text)

    Integer(text, 10)
  end
end
