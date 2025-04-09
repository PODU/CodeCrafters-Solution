# frozen_string_literal: true

# Turns a line into commands: quotes, escapes, $VAR expansion and the |, & and >
# operators, in one pass. Expansion happens here because word splitting depends on the
# quotes around a value.
module Parser
  Redirection = Struct.new(:fd, :target, :append)
  Command = Struct.new(:argv, :redirections)
  ParsedLine = Struct.new(:commands, :background)

  class SyntaxError < StandardError
    attr_reader :token

    def initialize(token)
      @token = token
      super("syntax error near unexpected token `#{token}'")
    end
  end

  NAME = /\A[A-Za-z_][A-Za-z0-9_]*\z/

  def self.valid_name?(name) = NAME.match?(name)

  def self.parse(line, &lookup) = Scanner.new(line, lookup).parse

  class Scanner
    def initialize(input, lookup)
      @input = input
      @lookup = lookup
      @pos = 0
      @word = +""
      @in_word = false
      @plain = true # the current word has no quotes, escapes or expansions
      @commands = []
      @current = Command.new([], [])
      @has_content = false
      @expecting_target = false
      @target_fd = 1
      @target_append = false
      @background = false
    end

    def parse
      while @pos < @input.length
        c = @input[@pos]
        case c
        when "'" then single_quoted
        when '"' then double_quoted
        when "\\" then escape
        when "$" then expansion(false)
        when "|" then pipe
        when "&" then ampersand
        when ">" then redirection
        when "~" then tilde
        else
          if space?(c)
            end_word
          else
            start_word
            @word << c
          end
          @pos += 1
        end
      end

      end_word
      raise SyntaxError, "newline" if @expecting_target

      if @has_content
        end_command
      elsif !@commands.empty?
        raise SyntaxError, "newline" # the line ended right after a |
      end
      ParsedLine.new(@commands, @background)
    end

    private

    def space?(c) = c.match?(/\s/)

    def single_quoted
      start_quoted_word
      close = @input.index("'", @pos + 1) || @input.length
      @word << @input[(@pos + 1)...close]
      @pos = close + 1
    end

    def double_quoted
      start_quoted_word
      @pos += 1
      while @pos < @input.length && @input[@pos] != '"'
        c = @input[@pos]
        if c == "\\" && @pos + 1 < @input.length && "\"\\$`\n".include?(@input[@pos + 1])
          @word << @input[@pos + 1]
          @pos += 2
        elsif c == "$"
          expansion(true)
        else
          @word << c
          @pos += 1
        end
      end
      @pos += 1
    end

    def escape
      start_quoted_word
      @word << @input[@pos + 1] if @pos + 1 < @input.length
      @pos += 2
    end

    # $NAME and ${NAME}. Anything else starting with $ is just a dollar sign.
    def expansion(quoted)
      if @input[@pos + 1] == "{"
        name_start = @pos + 2
        name_end = @input.index("}", name_start)
        following = name_end && name_end + 1
      else
        name_start = @pos + 1
        name_end = name_start
        name_end += 1 while name_end < @input.length && @input[name_end].match?(/[A-Za-z0-9_]/)
        following = name_end
      end

      if name_end.nil? || !Parser.valid_name?(@input[name_start...name_end])
        start_word unless quoted
        @word << "$"
        @pos += 1
        return
      end

      value = @lookup.call(@input[name_start...name_end])
      @pos = following
      @plain = false
      @has_content = true
      return if value.nil? # an unset name adds nothing, not even an empty word

      if quoted
        @word << value
        return
      end
      value.each_char do |ch| # unquoted values are split into words
        if space?(ch)
          end_word
        else
          start_word
          @word << ch
        end
      end
      @plain = false
    end

    def pipe
      end_word
      raise SyntaxError, "|" if @expecting_target || !@has_content

      end_command
      @pos += 1
    end

    def ampersand
      end_word
      # There's no && or mid-line &, so the only legal place is the very end.
      if @expecting_target || !@has_content || !@input[(@pos + 1)..].strip.empty?
        raise SyntaxError, "&"
      end

      @background = true
      @pos = @input.length
    end

    def redirection
      fd = 1
      # The 2 in `cmd 2> file` arrives as an ordinary word, so claim it here.
      # `cmd "2"> file` and `cmd a2> file` stay as normal arguments.
      if @in_word && @plain && %w[1 2].include?(@word)
        fd = @word.to_i
        @word = +""
        @in_word = false
      end
      end_word
      raise SyntaxError, ">" if @expecting_target

      append = @input[@pos + 1] == ">"
      @pos += append ? 2 : 1
      @expecting_target = true
      @target_fd = fd
      @target_append = append
      @has_content = true
    end

    def tilde
      following = @input[@pos + 1]
      stands_alone = following.nil? || following == "/" || space?(following)
      home = @lookup.call("HOME")
      if !@in_word && stands_alone && home
        start_quoted_word
        @word << home
      else
        start_word
        @word << "~"
      end
      @pos += 1
    end

    def start_word
      unless @in_word
        @in_word = true
        @plain = true
      end
      @has_content = true
    end

    def start_quoted_word
      start_word
      @plain = false
    end

    def end_word
      return unless @in_word

      if @expecting_target
        @current.redirections << Redirection.new(@target_fd, @word, @target_append)
        @expecting_target = false
      else
        @current.argv << @word
      end
      @word = +""
      @in_word = false
    end

    def end_command
      @commands << @current
      @current = Command.new([], [])
      @has_content = false
    end
  end
end
