# frozen_string_literal: true

require_relative "database"
require_relative "errors"
require_relative "numbers"
require_relative "resp"
require_relative "stream"

class StreamCommands
  def initialize(db)
    @db = db
  end

  def register(handlers)
    handlers["XADD"] = method(:add)
    handlers["XRANGE"] = method(:range)
    handlers["XREAD"] = method(:read)
  end

  private

  def add(_client, args)
    key = args.fetch(1)
    fields = args.drop(3)
    raise WrongArity if fields.empty? || fields.size.odd?

    stream = @db.get_typed(key, Stream)
    # Work the ID out before creating anything, so a rejected XADD leaves no empty stream behind.
    id = next_id(args.fetch(2), stream.nil? ? StreamId::ZERO : stream.last_id)
    if stream.nil?
      stream = Stream.new
      @db.put(key, stream)
    end
    stream.entries << StreamEntry.new(id, fields)
    stream.last_id = id
    @db.touch(key)
    Resp.bulk(id.to_s)
  end

  # Handles the three ways to give an ID: 5-3, 5-* and *.
  def next_id(requested, last)
    if requested == "*"
      millis = [Database.now_ms, last.millis].max
      id = StreamId.new(millis, millis == last.millis ? last.sequence + 1 : 0)
    else
      dash = requested.byteindex("-")
      millis = parse_part(dash.nil? ? requested : requested.byteslice(0, dash))
      sequence = dash.nil? ? "0" : requested.byteslice(dash + 1, requested.bytesize - dash - 1)
      if sequence == "*"
        # Time 0 starts at sequence 1, because 0-0 isn't a valid ID.
        following = if millis == last.millis
                      last.sequence + 1
                    else
                      millis.zero? ? 1 : 0
                    end
        id = StreamId.new(millis, following)
      else
        id = StreamId.new(millis, parse_part(sequence))
      end
    end

    raise CommandError, "ERR The ID specified in XADD must be greater than 0-0" if id == StreamId::ZERO
    if id <= last
      raise CommandError, "ERR The ID specified in XADD is equal or smaller than the target stream top item"
    end

    id
  end

  def range(_client, args)
    stream = @db.get_typed(args.fetch(1), Stream)
    first = parse_bound(args.fetch(2), false)
    last = parse_bound(args.fetch(3), true)
    return Resp::EMPTY_ARRAY if stream.nil?

    matches = stream.entries.select { |entry| entry.id >= first && entry.id <= last }
    Resp.array(matches.map { |entry| encode(entry) })
  end

  # XREAD [BLOCK ms] STREAMS key1 key2 ... id1 id2 ...
  # Runs with the database lock held; Database#wait releases it while blocked.
  def read(_client, args)
    block_millis = nil
    streams_at = -1
    i = 1
    while i < args.size && streams_at.negative?
      case args[i].upcase
      when "BLOCK"
        i += 1
        block_millis = Numbers.parse_long(args.fetch(i))
      when "COUNT"
        i += 1 # accepted, but we always return everything
      when "STREAMS"
        streams_at = i
      else
        raise CommandError, "ERR syntax error"
      end
      i += 1
    end
    remaining = args.size - streams_at - 1
    if streams_at.negative? || remaining.zero? || remaining.odd?
      raise CommandError,
            "ERR Unbalanced 'xread' list of streams: for each stream key an ID must be specified."
    end

    count = remaining / 2
    keys = args[streams_at + 1, count]
    after = (0...count).map do |n|
      id = args[streams_at + 1 + count + n]
      if id == "$"
        # $ means "only what arrives from now on", so pin it to today's last ID.
        stream = @db.get_typed(keys[n], Stream)
        stream.nil? ? StreamId::ZERO : stream.last_id
      else
        parse_bound(id, false)
      end
    end

    deadline = block_millis.nil? || block_millis.zero? ? nil : Database.now_ms + block_millis
    loop do
      found = new_entries(keys, after)
      return Resp.array(found) unless found.empty?
      return Resp::NULL_ARRAY if block_millis.nil?

      if deadline.nil?
        @db.wait
      else
        wait = deadline - Database.now_ms
        return Resp::NULL_ARRAY if wait <= 0

        @db.wait(wait / 1000.0)
      end
    end
  end

  def new_entries(keys, after)
    result = []
    keys.each_with_index do |key, i|
      stream = @db.get_typed(key, Stream)
      next if stream.nil?

      entries = stream.entries.select { |entry| entry.id > after[i] }.map { |entry| encode(entry) }
      result << Resp.array([Resp.bulk(key), Resp.array(entries)]) unless entries.empty?
    end
    result
  end

  # Range ends: - and + for the very start and end, and a bare time means all of its sequences.
  def parse_bound(text, is_end)
    return StreamId::ZERO if text == "-"
    return StreamId::MAX if text == "+"

    dash = text.byteindex("-")
    return StreamId.new(parse_part(text), is_end ? Numbers::LONG_MAX : 0) if dash.nil?

    StreamId.new(parse_part(text.byteslice(0, dash)),
                 parse_part(text.byteslice(dash + 1, text.bytesize - dash - 1)))
  end

  def parse_part(text)
    value = Numbers.parse_long(text)
    return value unless value.negative?

    raise CommandError, "ERR Invalid stream ID specified as stream command argument"
  rescue NotAnInteger
    raise CommandError, "ERR Invalid stream ID specified as stream command argument"
  end

  def encode(entry)
    Resp.array([Resp.bulk(entry.id.to_s), Resp.bulk_array(entry.fields)])
  end
end
