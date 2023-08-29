# frozen_string_literal: true

require_relative "database"
require_relative "errors"
require_relative "numbers"
require_relative "resp"

class ListCommands
  # Turns Redis-style inclusive start and stop indexes, where negative values
  # count back from the end, into real ones. Nil means the range is empty.
  def self.resolve_range(start, stop, length)
    start = [0, length + start].max if start.negative?
    stop = length + stop if stop.negative?
    stop = [stop, length - 1].min
    return nil if start >= length || start > stop

    [start, stop]
  end

  # write_log is called with ["LPOP", key] when BLPOP pops something.
  def initialize(db, write_log)
    @db = db
    @write_log = write_log
    # Clients blocked in BLPOP, per key, in the order they started waiting.
    # Whoever has waited longest gets the next element.
    @waiting = {}
  end

  def register(handlers)
    handlers["RPUSH"] = ->(_client, args) { push(args, false) }
    handlers["LPUSH"] = ->(_client, args) { push(args, true) }
    handlers["LRANGE"] = method(:range)
    handlers["LLEN"] = lambda do |_client, args|
      list = list(args.fetch(1))
      Resp.integer(list.nil? ? 0 : list.size)
    end
    handlers["LPOP"] = method(:pop)
    handlers["BLPOP"] = method(:blocking_pop)
  end

  private

  def push(args, at_front)
    key = args.fetch(1)
    values = args.drop(2)
    raise WrongArity if values.empty?

    list = list(key)
    if list.nil?
      list = []
      @db.put(key, list)
    end
    values.each do |value|
      if at_front
        list.unshift(value) # so LPUSH a b c gives c b a, like Redis
      else
        list.push(value)
      end
    end
    @db.touch(key)
    Resp.integer(list.size)
  end

  def range(_client, args)
    list = list(args.fetch(1))
    return Resp::EMPTY_ARRAY if list.nil?

    bounds = ListCommands.resolve_range(Numbers.parse_long(args.fetch(2)),
                                        Numbers.parse_long(args.fetch(3)), list.size)
    bounds.nil? ? Resp::EMPTY_ARRAY : Resp.bulk_array(list[bounds[0]..bounds[1]])
  end

  def pop(_client, args)
    key = args.fetch(1)
    list = list(key)
    return Resp.bulk(list.nil? ? nil : remove_first(key, list, 1)[0]) if args.size < 3

    count = Numbers.parse_int(args[2])
    raise CommandError, "ERR value is out of range, must be positive" if count.negative?

    list.nil? ? Resp::NULL_ARRAY : Resp.bulk_array(remove_first(key, list, count))
  end

  # Runs with the database lock held; Database#wait releases it while blocked.
  def blocking_pop(_client, args)
    keys = args[1...-1] || []
    raise WrongArity if keys.empty?

    seconds =
      begin
        Numbers.parse_double(args[-1])
      rescue NotAFloat
        raise CommandError, "ERR timeout is not a float or out of range"
      end
    raise CommandError, "ERR timeout is negative" if seconds.negative?

    ticket = Object.new
    keys.each { |key| (@waiting[key] ||= []) << ticket }
    deadline = seconds.zero? ? nil : Database.now_ms + timeout_millis(seconds)
    begin
      loop do
        keys.each do |key|
          list = list(key)
          next unless !list.nil? && @waiting[key].first.equal?(ticket)

          value = remove_first(key, list, 1)[0]
          # Replicas and the AOF need a plain pop. Replaying a BLPOP could block them.
          @write_log.call(["LPOP", key])
          return Resp.bulk_array([key, value])
        end
        if deadline.nil?
          @db.wait
        else
          remaining = deadline - Database.now_ms
          return Resp::NULL_ARRAY if remaining <= 0

          @db.wait(remaining / 1000.0)
        end
      end
    ensure
      keys.each do |key|
        queue = @waiting[key]
        next if queue.nil?

        queue.delete(ticket)
        @waiting.delete(key) if queue.empty?
      end
      @db.notify_all # the next client in line may be able to go now
    end
  end

  # Java's (long) Math.ceil(seconds * 1000): NaN gives 0, so it times out at once.
  def timeout_millis(seconds)
    millis = seconds * 1000
    return 0 if millis.nan?
    return Numbers::LONG_MAX if millis.infinite?

    millis.ceil
  end

  def remove_first(key, list, count)
    taken = list.shift([count, list.size].min)
    if list.empty?
      @db.remove(key) # Redis never keeps an empty list around
    else
      @db.touch(key)
    end
    taken
  end

  def list(key)
    @db.get_typed(key, Array)
  end
end
