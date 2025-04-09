# frozen_string_literal: true

# Raw mode through stty, which works on whatever its stdin is. Only used when stdin is
# a terminal; the editor itself runs either way. (IO#raw! would also turn off output
# processing, so "\n" would stop returning to the first column.)
class Terminal
  def initialize
    @original = $stdin.tty? ? stty("-g")&.strip : nil
  end

  def enter_raw_mode
    # -isig hands us Ctrl-C as a plain byte, so it can clear the line while editing.
    stty("-icanon", "-echo", "-isig", "min", "1", "time", "0") if @original
  end

  def leave_raw_mode
    stty(@original) if @original
  end

  private

  def stty(*args)
    output = IO.popen(["stty", *args], in: $stdin, err: File::NULL, &:read)
    $?.success? ? output : nil
  rescue SystemCallError
    nil
  end
end

# A small stand-in for readline: typing, cursor keys, history and TAB completion.
class LineEditor
  BELL = "\a"
  CLEAR_LINE = "\r\e[K"

  CTRL_A = 1
  CTRL_C = 3
  CTRL_D = 4
  CTRL_E = 5
  BACKSPACE = 8
  TAB = 9
  NEWLINE = 10
  RETURN = 13
  CTRL_U = 21
  ESCAPE = 27
  DELETE = 127

  def initialize(history, completer)
    @terminal = Terminal.new
    @history = history
    @completer = completer
    @line = +""
    @cursor = 0
    @prompt = ""
  end

  # The next line, or nil at end of input.
  def read_line(prompt)
    # Go raw before showing the prompt, so nothing typed straight away gets echoed by
    # the terminal behind our back.
    @terminal.enter_raw_mode
    begin
      write(prompt)
      edit(prompt)
    ensure
      @terminal.leave_raw_mode
    end
  end

  def leave_raw_mode = @terminal.leave_raw_mode

  private

  def write(text) = $stdout.write(text)

  def move_left(columns) = columns.zero? ? "" : "\e[#{columns}D"

  # One byte straight from the descriptor. Ruby's buffered reads could swallow input
  # meant for the program the user is about to run.
  def read_byte
    $stdin.sysread(1).ord
  rescue Errno::EINTR
    retry # a background job finishing (SIGCHLD) interrupts the read
  rescue EOFError, SystemCallError
    -1
  end

  def edit(prompt)
    @prompt = prompt
    @line = +""
    @cursor = 0
    entries = @history.entries
    position = entries.length
    unfinished = ""
    previous_was_tab = false

    loop do
      key = read_byte
      case key
      when -1 then return @line.empty? ? nil : @line
      when NEWLINE, RETURN
        write("\n")
        return @line
      when TAB then complete(previous_was_tab)
      when BACKSPACE, DELETE then delete_before_cursor
      when ESCAPE
        next unless read_byte == "[".ord

        code = read_byte
        next if code.negative?

        case code.chr
        when "A"
          if position.positive?
            unfinished = @line.dup if position == entries.length
            position -= 1
            replace_line(entries[position])
          end
        when "B"
          if position < entries.length
            position += 1
            replace_line(position == entries.length ? unfinished : entries[position])
          end
        when "C" then move_cursor([@cursor + 1, @line.length].min)
        when "D" then move_cursor([@cursor - 1, 0].max)
        when "H" then move_cursor(0)
        when "F" then move_cursor(@line.length)
        when "3"
          read_byte # the ~ that ends the Delete key's sequence
          delete_at_cursor
        end
      when CTRL_A then move_cursor(0)
      when CTRL_E then move_cursor(@line.length)
      when CTRL_U
        @line = @line[@cursor..]
        @cursor = 0
        redraw
      when CTRL_C
        write("^C\n#{prompt}")
        @line = +""
        @cursor = 0
        position = entries.length
        unfinished = ""
      when CTRL_D
        if @line.empty?
          write("\n")
          return nil
        end
        delete_at_cursor
      else
        insert(read_character(key)) if key >= 0x20
      end
      previous_was_tab = key == TAB
    end
  end

  # Non-ASCII characters arrive as several bytes, and the first says how many follow.
  def read_character(first)
    extra = if first >= 0xF0 then 3
            elsif first >= 0xE0 then 2
            elsif first >= 0xC0 then 1
            else 0
            end
    bytes = [first] + Array.new(extra) { read_byte }
    bytes.pack("C*").force_encoding(Encoding::UTF_8).scrub
  end

  def complete(second_tab_in_a_row)
    completion = @completer.complete(@line, @cursor)
    if completion.replacement
      @line = @line[0...completion.word_start] + completion.replacement + @line[@cursor..]
      @cursor = completion.word_start + completion.replacement.length
      redraw
    elsif second_tab_in_a_row && !completion.choices.empty?
      write("\n#{completion.choices.join("  ")}\n")
      redraw
    else
      write(BELL)
    end
  end

  def insert(text)
    @line = @line[0...@cursor] + text + @line[@cursor..]
    @cursor += text.length
    rest = @line[@cursor..]
    write(text + rest + move_left(rest.length))
  end

  def delete_before_cursor
    return if @cursor.zero?

    @line = @line[0...(@cursor - 1)] + @line[@cursor..]
    @cursor -= 1
    rest = @line[@cursor..]
    write("\b#{rest} #{move_left(rest.length + 1)}")
  end

  def delete_at_cursor
    return if @cursor == @line.length

    @line = @line[0...@cursor] + @line[(@cursor + 1)..]
    rest = @line[@cursor..]
    write("#{rest} #{move_left(rest.length + 1)}")
  end

  def move_cursor(position)
    if position < @cursor
      write(move_left(@cursor - position))
    elsif position > @cursor
      write("\e[#{position - @cursor}C")
    end
    @cursor = position
  end

  def replace_line(text)
    @line = text.dup
    @cursor = @line.length
    redraw
  end

  def redraw
    write("#{CLEAR_LINE}#{@prompt}#{@line}#{move_left(@line.length - @cursor)}")
  end
end
