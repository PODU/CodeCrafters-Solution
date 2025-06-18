# frozen_string_literal: true

module Lox
  # Splits source text into tokens. Bad characters are reported and skipped, so scanning always reaches the end.
  class Scanner
    SINGLE = {
      "(" => :left_paren, ")" => :right_paren, "{" => :left_brace, "}" => :right_brace, "," => :comma,
      "." => :dot, "-" => :minus, "+" => :plus, ";" => :semicolon, "*" => :star
    }.freeze

    # A character that may be followed by "=": [type alone, type with "="].
    WITH_EQUAL = {
      "!" => %i[bang bang_equal], "=" => %i[equal equal_equal],
      "<" => %i[less less_equal], ">" => %i[greater greater_equal]
    }.freeze

    def initialize(source, reporter)
      @chars = source.chars # indexing an Array is O(1), unlike a UTF-8 String
      @reporter = reporter
      @tokens = []
      @start = 0
      @current = 0
      @line = 1
    end

    def scan_tokens
      until at_end?
        @start = @current
        scan_token
      end
      @tokens << Token.new(:eof, "", nil, @line)
    end

    private

    def scan_token
      c = advance
      if SINGLE.key?(c)
        add(SINGLE[c])
      elsif WITH_EQUAL.key?(c)
        alone, with_equal = WITH_EQUAL[c]
        add(match("=") ? with_equal : alone)
      elsif c == "/"
        if match("/")
          advance while peek != "\n" && !at_end? # a comment runs to the end of the line
        else
          add(:slash)
        end
      elsif [" ", "\r", "\t"].include?(c)
        # skip
      elsif c == "\n"
        @line += 1
      elsif c == '"'
        string
      elsif digit?(c)
        number
      elsif alpha?(c)
        identifier
      else
        @reporter.error_at_line(@line, "Unexpected character: #{c}")
      end
    end

    def string
      while peek != '"' && !at_end?
        @line += 1 if peek == "\n" # strings may span lines
        advance
      end
      if at_end?
        @reporter.error_at_line(@line, "Unterminated string.")
        return
      end
      advance # the closing quote
      add(:string, @chars[(@start + 1)...(@current - 1)].join)
    end

    def number
      advance while digit?(peek)
      # A dot only belongs to the number if a digit follows it, so 123. is 123 then a DOT.
      if peek == "." && digit?(peek_next)
        advance
        advance while digit?(peek)
      end
      add(:number, text.to_f)
    end

    def identifier
      advance while alpha?(peek) || digit?(peek)
      add(KEYWORDS.fetch(text, :identifier))
    end

    def match(expected)
      return false if at_end? || @chars[@current] != expected

      @current += 1
      true
    end

    def peek
      at_end? ? "\0" : @chars[@current]
    end

    def peek_next
      @current + 1 >= @chars.length ? "\0" : @chars[@current + 1]
    end

    def advance
      c = @chars[@current]
      @current += 1
      c
    end

    def at_end?
      @current >= @chars.length
    end

    def text
      @chars[@start...@current].join
    end

    def add(type, literal = nil)
      @tokens << Token.new(type, text, literal, @line)
    end

    def digit?(c)
      c >= "0" && c <= "9"
    end

    def alpha?(c)
      (c >= "a" && c <= "z") || (c >= "A" && c <= "Z") || c == "_"
    end
  end
end
