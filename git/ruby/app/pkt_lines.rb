# frozen_string_literal: true

require_relative "repository"

# Git's pkt-line framing: four hex digits giving the length (including those
# four digits), then the data. "0000" is a flush packet that marks the end of
# a section, and it carries no data.
class PktLines
  FLUSH = "0000"

  def self.line(text)
    format("%04x", text.bytesize + 4) + text
  end

  def initialize(data)
    @data = data.b
    @position = 0
  end

  def more?
    @position + 4 <= @data.bytesize
  end

  # The next line's data, or nil for a flush packet.
  def next_line
    digits = @data[@position, 4]
    raise GitError, "malformed pkt-line at byte #{@position}" unless digits.match?(/\A\h{4}\z/)

    length = digits.to_i(16)
    if length.zero?
      @position += 4
      return nil
    end
    raise GitError, "malformed pkt-line at byte #{@position}" if length < 4 || @position + length > @data.bytesize

    line = @data[@position + 4, length - 4]
    @position += length
    line
  end

  # Whatever comes after the lines read so far. The packfile, after the upload-pack NAK.
  def rest
    @data[@position..]
  end
end
