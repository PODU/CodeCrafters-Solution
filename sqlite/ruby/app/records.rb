# frozen_string_literal: true

require_relative "cursor"

# The record format, which is how SQLite stores a row: a header listing each
# column's "serial type", then the column values back to back.
# https://www.sqlite.org/fileformat.html#record_format
#
# Values come back as nil, Integer, Float or String. Text is a UTF-8 string,
# and a blob is a binary (ASCII-8BIT) one, which is how Values tells them apart.
module Records
  def self.decode(payload, text_encoding)
    header = Cursor.new(payload, 0)
    header_size = header.varint # this count includes the varint itself
    serial_types = []
    serial_types << header.varint while header.position < header_size

    body = Cursor.new(payload, header_size)
    serial_types.map { |serial_type| read_value(body, serial_type, text_encoding) }
  end

  def self.read_value(body, serial_type, text_encoding)
    case serial_type
    when 0 then nil
    when 1..4 then body.signed(serial_type)
    when 5 then body.signed(6)
    when 6 then body.signed(8)
    when 7 then body.take(8).unpack1("G") # a big-endian double
    when 8 then 0 # the constants 0 and 1 take no space in the body at all
    when 9 then 1
    when 10, 11 then raise Database::Error, "reserved serial type #{serial_type}"
    else
      # From 12 up: even numbers are blobs, odd numbers are text.
      return body.take((serial_type - 12) / 2) if serial_type.even?

      text = body.take((serial_type - 13) / 2).force_encoding(text_encoding)
      return text if text_encoding == Encoding::UTF_8

      text.encode(Encoding::UTF_8, invalid: :replace, undef: :replace)
    end
  end
  private_class_method :read_value
end
