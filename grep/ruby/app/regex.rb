# frozen_string_literal: true

# A bad pattern, reported as "grep: <message>" with exit code 2.
class PatternError < StandardError; end

# A small backtracking regex engine. It understands literals, ., \d, \w, \s,
# [classes], ^ and $, groups with |, the quantifiers * + ? {n} {n,} {n,m},
# and backreferences like \1. Ruby's own Regexp is never used.
#
# Matching is continuation-passing: each piece of the pattern matches what it
# can and then calls a lambda with the position it stopped at, to match the
# rest. When that fails, the piece tries its next option. Text is an array of
# characters (code points, not bytes).
class Regex
  # The state of one matching attempt: the text, plus what each group captured.
  class Attempt
    attr_reader :text, :group_start, :group_end

    def initialize(text, group_count)
      @text = text
      @group_start = Array.new(group_count + 1, -1)
      @group_end = Array.new(group_count + 1, 0)
    end
  end

  # Anything that consumes exactly one character.
  class CharTest
    def initialize(&accepts)
      @accepts = accepts
    end

    def accepts?(ch)
      @accepts.call(ch)
    end

    def match(attempt, position, after)
      position < attempt.text.length && @accepts.call(attempt.text[position]) && after.call(position + 1)
    end
  end

  class StartOfLine
    def match(_attempt, position, after)
      position.zero? && after.call(position)
    end
  end

  class EndOfLine
    def match(attempt, position, after)
      position == attempt.text.length && after.call(position)
    end
  end

  class Sequence
    def initialize(parts)
      @parts = parts
    end

    def match(attempt, position, after)
      match_from(0, attempt, position, after)
    end

    private

    def match_from(index, attempt, position, after)
      return after.call(position) if index == @parts.length

      @parts[index].match(attempt, position, ->(next_position) { match_from(index + 1, attempt, next_position, after) })
    end
  end

  class Alternation
    def initialize(options)
      @options = options
    end

    def match(attempt, position, after)
      @options.any? { |option| option.match(attempt, position, after) }
    end
  end

  # A (...) group, which remembers what it matched for backreferences.
  class Group
    def initialize(number, body)
      @number = number
      @body = body
    end

    def match(attempt, position, after)
      previous_start = attempt.group_start[@number]
      previous_end = attempt.group_end[@number]
      record = lambda do |end_position|
        attempt.group_start[@number] = position
        attempt.group_end[@number] = end_position
        next true if after.call(end_position)

        # This path failed, so what it captured mustn't leak into the next one we try.
        attempt.group_start[@number] = previous_start
        attempt.group_end[@number] = previous_end
        false
      end
      @body.match(attempt, position, record)
    end
  end

  # \1, \2 and so on: the exact text a group matched earlier.
  class Backreference
    def initialize(number)
      @number = number
    end

    def match(attempt, position, after)
      start = attempt.group_start[@number]
      return false if start.negative? # the group hasn't matched anything yet

      length = attempt.group_end[@number] - start
      return false if position + length > attempt.text.length

      attempt.text[position, length] == attempt.text[start, length] && after.call(position + length)
    end
  end

  # body{min,max}, greedy: take as many as possible, then give them back one at a time.
  class Repeat
    def initialize(body, min, max)
      @body = body
      @min = min
      @max = max
    end

    def match(attempt, position, after)
      return match_chars(attempt, position, after) if @body.is_a?(CharTest)

      match_count(0, attempt, position, after)
    end

    private

    # One character at a time, as in .* or \d+: count how far it can go in a loop
    # instead of recursing once per character, so long lines don't run out of stack.
    def match_chars(attempt, position, after)
      text = attempt.text
      count = 0
      count += 1 while count < @max && position + count < text.length && @body.accepts?(text[position + count])
      count.downto(@min) { |n| return true if after.call(position + n) }
      false
    end

    def match_count(count, attempt, position, after)
      # A repetition that matched nothing would loop forever, so it only
      # counts while we still owe the minimum.
      one_more = lambda do |next_position|
        (next_position != position || count < @min) && match_count(count + 1, attempt, next_position, after)
      end
      return true if count < @max && @body.match(attempt, position, one_more)

      count >= @min && after.call(position)
    end
  end

  def self.compile(pattern)
    parser = Parser.new(pattern)
    root = parser.parse_alternation
    raise PatternError, "Unmatched ) or \\)" if parser.position < parser.length

    new(root, parser.group_count)
  end

  def initialize(root, group_count)
    @root = root
    @group_count = group_count
  end

  # Finds the leftmost match that starts at or after from, in an array of
  # characters, and returns [start, end], or nil if there's none. Among matches
  # starting at the same place, the first one the pattern reaches wins.
  def find(text, from = 0)
    from.upto(text.length) do |start|
      finish = nil
      attempt = Attempt.new(text, @group_count)
      return [start, finish] if @root.match(attempt, start, lambda { |position|
        finish = position
        true
      })
    end
    nil
  end

  # Turns the pattern text into nodes.
  class Parser
    attr_reader :position, :group_count

    def initialize(pattern)
      # Arguments arrive in the locale's encoding (binary under LANG=C); read them as UTF-8
      # so a non-ASCII pattern character compares equal to the same character in a line.
      @pattern = pattern.dup.force_encoding(Encoding::UTF_8).chars
      @position = 0
      @group_count = 0
    end

    def length
      @pattern.length
    end

    # a|b|c, up to a closing ) or the end of the pattern.
    def parse_alternation
      options = [parse_sequence]
      while peek == "|"
        @position += 1
        options << parse_sequence
      end
      options.length == 1 ? options[0] : Alternation.new(options)
    end

    private

    def parse_sequence
      parts = []
      parts << parse_quantifiers(parse_atom) while @position < length && peek != "|" && peek != ")"
      parts.length == 1 ? parts[0] : Sequence.new(parts)
    end

    def parse_quantifiers(atom)
      while @position < length
        case peek
        when "*" then atom = Repeat.new(atom, 0, Float::INFINITY)
        when "+" then atom = Repeat.new(atom, 1, Float::INFINITY)
        when "?" then atom = Repeat.new(atom, 0, 1)
        when "{"
          bounds = parse_braces
          return atom if bounds.nil? # not a real quantifier, so the { stays an ordinary character

          atom = Repeat.new(atom, bounds[0], bounds[1])
          next
        else
          return atom
        end
        @position += 1
      end
      atom
    end

    # {n}, {n,} or {n,m}. Leaves the position alone and returns nil if it's none of those.
    def parse_braces
      cursor = @position + 1
      min = 0
      digits = 0
      while digit?(@pattern[cursor])
        min = (min * 10) + @pattern[cursor].to_i
        cursor += 1
        digits += 1
      end
      return nil if digits.zero?

      max = min
      if @pattern[cursor] == ","
        cursor += 1
        max = Float::INFINITY # {n,} has no upper limit
        if digit?(@pattern[cursor])
          max = 0
          while digit?(@pattern[cursor])
            max = (max * 10) + @pattern[cursor].to_i
            cursor += 1
          end
        end
      end
      return nil unless @pattern[cursor] == "}"
      raise PatternError, "Invalid content of \\{\\}" if max < min

      @position = cursor + 1
      [min, max]
    end

    def parse_atom
      c = @pattern[@position]
      @position += 1
      case c
      when "("
        number = (@group_count += 1) # numbered by where the ( is, so outer groups come first
        body = parse_alternation
        raise PatternError, "Unmatched ( or \\(" unless peek == ")"

        @position += 1
        Group.new(number, body)
      when "[" then parse_class
      when "." then CharTest.new { |ch| ch != "\n" }
      when "^" then StartOfLine.new
      when "$" then EndOfLine.new
      when "\\"
        raise PatternError, "Trailing backslash" if @position >= length

        escaped = @pattern[@position]
        @position += 1
        return Backreference.new(escaped.to_i) if escaped >= "1" && escaped <= "9"

        test = Parser.shorthand_class(escaped) || ->(ch) { ch == escaped }
        CharTest.new(&test)
      else
        CharTest.new { |ch| ch == c }
      end
    end

    # [abc], [^abc], [a-z0-9_], and \d or \w inside the brackets.
    def parse_class
      negated = peek == "^"
      @position += 1 if negated

      members = []
      first = true
      loop do
        raise PatternError, "Unmatched [, [^, [:, [., or [=" if @position >= length

        c = @pattern[@position]
        @position += 1
        break if c == "]" && !first # a ] straight after [ or [^ is just a character

        first = false
        if c == "\\" && @position < length
          escaped = @pattern[@position]
          @position += 1
          members << (Parser.shorthand_class(escaped) || ->(ch) { ch == escaped })
        elsif peek == "-" && @position + 1 < length && @pattern[@position + 1] != "]"
          to = @pattern[@position + 1]
          @position += 2
          # Single characters compare by code point, since UTF-8 keeps that order.
          members << ->(ch) { ch >= c && ch <= to }
        else
          members << ->(ch) { ch == c }
        end
      end

      CharTest.new do |ch|
        in_class = members.any? { |member| member.call(ch) }
        negated ? !in_class : in_class
      end
    end

    # ASCII only, like grep in the C locale: \w doesn't cover accented letters.
    DIGIT = ->(ch) { ch >= "0" && ch <= "9" }
    WORD = ->(ch) { ch == "_" || DIGIT.call(ch) || (ch >= "a" && ch <= "z") || (ch >= "A" && ch <= "Z") }
    SPACE = ->(ch) { ch == " " || (ch >= "\t" && ch <= "\r") } # tab, newline, vertical tab, form feed, return

    def self.shorthand_class(letter)
      case letter
      when "d" then DIGIT
      when "D" then ->(ch) { !DIGIT.call(ch) }
      when "w" then WORD
      when "W" then ->(ch) { !WORD.call(ch) }
      when "s" then SPACE
      when "S" then ->(ch) { !SPACE.call(ch) }
      end
    end

    def digit?(ch)
      !ch.nil? && ch >= "0" && ch <= "9"
    end

    def peek
      @pattern[@position]
    end
  end
end
