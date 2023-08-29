# frozen_string_literal: true

require_relative "database"
require_relative "errors"
require_relative "numbers"
require_relative "resp"

# Plain string keys, plus the commands that work on any key.
class StringCommands
  def initialize(db)
    @db = db
  end

  def register(handlers)
    handlers["SET"] = method(:set)
    handlers["GET"] = ->(_client, args) { Resp.bulk(@db.get_typed(args.fetch(1), String)) }
    handlers["DEL"] = method(:del)
    handlers["INCR"] = method(:incr)
    handlers["TYPE"] = ->(_client, args) { Resp.simple(@db.type_of(args.fetch(1))) }
    handlers["KEYS"] = method(:keys)
  end

  private

  def set(_client, args)
    key = args.fetch(1)
    deadline = nil
    i = 3
    while i < args.size
      case args[i].upcase
      when "EX"
        i += 1
        deadline = Database.now_ms + (Numbers.parse_long(args.fetch(i)) * 1000)
      when "PX"
        i += 1
        deadline = Database.now_ms + Numbers.parse_long(args.fetch(i))
      else
        raise CommandError, "ERR syntax error"
      end
      i += 1
    end
    @db.put(key, args.fetch(2))
    @db.expire_at(key, deadline)
    Resp::OK
  end

  def del(_client, args)
    raise WrongArity if args.size < 2

    Resp.integer(args.drop(1).count { |key| @db.remove(key) })
  end

  def incr(_client, args)
    key = args.fetch(1)
    current = @db.get_typed(key, String)
    begin
      value = (current.nil? ? 0 : Numbers.parse_long(current)) + 1
    rescue NotAnInteger
      raise CommandError, "ERR value is not an integer or out of range"
    end
    raise CommandError, "ERR value is not an integer or out of range" if value > Numbers::LONG_MAX

    @db.put(key, value.to_s.b)
    Resp.integer(value)
  end

  def keys(_client, args)
    pattern = glob_to_regex(args.fetch(1))
    Resp.bulk_array(@db.keys.select { |key| pattern.match?(key) })
  end

  # Redis patterns: * for anything, ? for one char, [abc] for a set, \ to escape.
  def glob_to_regex(glob)
    regex = String.new
    i = 0
    while i < glob.bytesize
      c = glob.byteslice(i, 1)
      case c
      when "*" then regex << ".*"
      when "?" then regex << "."
      when "["
        close = glob.byteindex("]", i + 1)
        if close.nil?
          regex << "\\["
        else
          set = glob.byteslice(i + 1, close - i - 1).gsub("\\") { "\\\\" }
          regex << "[" << (set.start_with?("^") ? "\\#{set}" : set) << "]"
          i = close
        end
      when "\\"
        if i + 1 < glob.bytesize
          i += 1
          regex << Regexp.escape(glob.byteslice(i, 1))
        end
      else
        regex << Regexp.escape(c)
      end
      i += 1
    end
    Regexp.new("\\A(?:#{regex})\\z".b, Regexp::MULTILINE | Regexp::NOENCODING)
  end
end
