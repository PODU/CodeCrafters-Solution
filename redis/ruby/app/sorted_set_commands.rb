# frozen_string_literal: true

require_relative "errors"
require_relative "list_commands"
require_relative "numbers"
require_relative "resp"
require_relative "zset"

class SortedSetCommands
  def self.parse_score(text)
    case text.downcase
    when "inf", "+inf" then Float::INFINITY
    when "-inf" then -Float::INFINITY
    else
      begin
        score = Numbers.parse_double(text)
      rescue NotAFloat
        raise CommandError, "ERR value is not a valid float"
      end
      raise CommandError, "ERR value is not a valid float" if score.nan?

      score
    end
  end

  def initialize(db)
    @db = db
  end

  def register(handlers)
    handlers["ZADD"] = method(:add)
    handlers["ZRANK"] = lambda do |_client, args|
      set = @db.get_typed(args.fetch(1), ZSet)
      rank = set&.rank(args.fetch(2))
      rank.nil? ? Resp::NULL_BULK : Resp.integer(rank)
    end
    handlers["ZRANGE"] = method(:range)
    handlers["ZCARD"] = lambda do |_client, args|
      set = @db.get_typed(args.fetch(1), ZSet)
      Resp.integer(set.nil? ? 0 : set.size)
    end
    handlers["ZSCORE"] = lambda do |_client, args|
      set = @db.get_typed(args.fetch(1), ZSet)
      score = set&.score(args.fetch(2))
      Resp.bulk(score.nil? ? nil : Numbers.format_number(score))
    end
    handlers["ZREM"] = method(:remove)
  end

  private

  def add(_client, args)
    key = args.fetch(1)
    pairs = args.drop(2)
    raise WrongArity if pairs.empty? || pairs.size.odd?

    # Parse every score first so a bad one leaves the set untouched.
    scores = pairs.each_slice(2).map { |score, _member| SortedSetCommands.parse_score(score) }

    set = @db.get_typed(key, ZSet)
    if set.nil?
      set = ZSet.new
      @db.put(key, set)
    end
    added = 0
    scores.each_with_index do |score, i|
      added += 1 if set.add(pairs[(i * 2) + 1], score)
    end
    @db.touch(key)
    Resp.integer(added)
  end

  def range(_client, args)
    set = @db.get_typed(args.fetch(1), ZSet)
    return Resp::EMPTY_ARRAY if set.nil?

    bounds = ListCommands.resolve_range(Numbers.parse_long(args.fetch(2)),
                                        Numbers.parse_long(args.fetch(3)), set.size)
    bounds.nil? ? Resp::EMPTY_ARRAY : Resp.bulk_array(set.range(bounds[0], bounds[1]))
  end

  def remove(_client, args)
    key = args.fetch(1)
    set = @db.get_typed(key, ZSet)
    return Resp.integer(0) if set.nil?

    removed = args.drop(2).count { |member| set.remove(member) }
    if set.size.zero?
      @db.remove(key)
    elsif removed.positive?
      @db.touch(key)
    end
    Resp.integer(removed)
  end
end
