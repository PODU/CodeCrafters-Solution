# frozen_string_literal: true

require_relative "numbers"

# A stream entry ID, ordered by time and then sequence number.
StreamId = Data.define(:millis, :sequence) do
  include Comparable

  def <=>(other)
    by_time = millis <=> other.millis
    by_time.zero? ? sequence <=> other.sequence : by_time
  end

  def to_s
    "#{millis}-#{sequence}"
  end
end

class StreamId
  ZERO = new(0, 0)
  MAX = new(Numbers::LONG_MAX, Numbers::LONG_MAX)
end

StreamEntry = Data.define(:id, :fields)

# The value stored under a stream key.
class Stream
  attr_reader :entries
  attr_accessor :last_id

  def initialize
    @entries = []
    @last_id = StreamId::ZERO
  end
end
