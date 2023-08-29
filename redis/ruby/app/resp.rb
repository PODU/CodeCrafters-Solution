# frozen_string_literal: true

require_relative "errors"
require_relative "numbers"

# Builds replies in the Redis wire format.
#
# Every string in this server is binary (ASCII-8BIT), one char per byte, so any
# bytes a client sends come back out untouched. Pieces are converted with #b
# before they're appended, so mixing encodings can never raise.
module Resp
  module_function

  def binary(text)
    text.encoding == Encoding::BINARY ? text : text.b
  end

  def simple(text)
    out = String.new(capacity: text.bytesize + 3)
    out << "+" << binary(text) << "\r\n"
  end

  def error(message)
    out = String.new(capacity: message.bytesize + 3)
    out << "-" << binary(message) << "\r\n"
  end

  def integer(value)
    out = String.new(capacity: 24)
    out << ":" << value.to_s << "\r\n"
  end

  def bulk(text)
    return NULL_BULK if text.nil?

    out = String.new(capacity: text.bytesize + 16)
    out << "$" << text.bytesize.to_s << "\r\n" << binary(text) << "\r\n"
  end

  def array(items)
    out = String.new(capacity: 16 + items.sum(&:bytesize))
    out << "*" << items.size.to_s << "\r\n"
    items.each { |item| out << item }
    out
  end

  # An array of bulk strings. That's also exactly how a command looks on the wire.
  def bulk_array(items)
    array(items.map { |item| bulk(item) })
  end

  def concat(parts)
    out = String.new(capacity: parts.sum(&:bytesize))
    parts.each { |part| out << part }
    out
  end

  def error?(reply)
    !reply.nil? && reply.getbyte(0) == 45 # '-'
  end

  OK = simple("OK").freeze
  NULL_BULK = "$-1\r\n".b.freeze
  NULL_ARRAY = "*-1\r\n".b.freeze
  EMPTY_ARRAY = "*0\r\n".b.freeze
end

# Reads commands off a connection (or out of a string), keeping count of the
# bytes consumed for replication offsets. Leftover bytes stay buffered, so a
# pipelined command or one split over many TCP reads both work.
class RespReader
  CHUNK = 64 * 1024
  STAR = 42   # '*'
  DOLLAR = 36 # '$'

  attr_reader :bytes_read

  # io may be nil, in which case only `data` is read (used to replay the AOF).
  def initialize(io, data = nil)
    @io = io
    @buffer = String.new(capacity: CHUNK)
    @buffer << data.b if data
    @position = 0
    @bytes_read = 0
  end

  # The next command as an array of binary strings, or nil once the other side hangs up.
  def read_command
    first = read_byte
    return nil if first.nil?

    if first != STAR
      # An "inline" command, which is what you get from typing into telnet or nc.
      line = [first].pack("C") << read_line
      trimmed = line.sub(/\A[\x00-\x20]+/, "").sub(/[\x00-\x20]+\z/, "")
      return trimmed.split(/[ \t\n\x0B\f\r]+/).reject(&:empty?)
    end

    count = Numbers.parse_int(read_line)
    args = []
    count.times do
      expect(DOLLAR)
      length = Numbers.parse_int(read_line)
      raise ProtocolError, "negative bulk length" if length.negative?

      args << read_exactly(length)
      read_exactly(2)
    end
    args
  rescue NotAnInteger
    raise ProtocolError, "bad length"
  end

  # One line, without its line ending.
  def read_line
    searched = @position
    loop do
      newline = @buffer.byteindex("\n", searched)
      if newline
        line = @buffer.byteslice(@position, newline - @position)
        consume(newline + 1 - @position)
        line = line.byteslice(0, line.bytesize - 1) if line.end_with?("\r")
        return line
      end
      searched = @buffer.bytesize
      offset_before = @position
      raise EOFError, "connection closed mid-line" unless fill

      # fill may have compacted the buffer, which moves everything down.
      searched -= offset_before - @position
    end
  end

  # The snapshot a master sends after FULLRESYNC: like a bulk string, minus the trailing CRLF.
  def read_snapshot
    expect(DOLLAR)
    length = Numbers.parse_int(read_line)
    raise ProtocolError, "negative snapshot length" if length.negative?

    read_exactly(length)
  rescue NotAnInteger
    raise ProtocolError, "bad snapshot length"
  end

  private

  def available
    @buffer.bytesize - @position
  end

  def read_byte
    return nil if available < 1 && !fill_until(1)

    byte = @buffer.getbyte(@position)
    consume(1)
    byte
  end

  def read_exactly(length)
    raise EOFError, "connection closed mid-value" unless fill_until(length)

    data = @buffer.byteslice(@position, length)
    consume(length)
    data
  end

  def expect(expected)
    byte = read_byte
    raise EOFError, "connection closed" if byte.nil?
    raise ProtocolError, "expected #{expected.chr} but got #{byte}" if byte != expected
  end

  def consume(count)
    @position += count
    @bytes_read += count
  end

  def fill_until(count)
    while available < count
      return false unless fill
    end
    true
  end

  # Reads more from the connection. False once it's closed.
  def fill
    return false if @io.nil?

    if @position.positive? && (@position >= @buffer.bytesize || @position > CHUNK)
      @buffer = @buffer.byteslice(@position, @buffer.bytesize - @position)
      @position = 0
    end
    @buffer << @io.readpartial(CHUNK)
    true
  rescue EOFError
    false
  end
end
