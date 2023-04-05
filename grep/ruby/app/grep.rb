# frozen_string_literal: true

require_relative "regex"

# Runs a compiled pattern over stdin or files and prints what grep would.
class Grep
  HIGHLIGHT_START = "\e[01;31m"
  HIGHLIGHT_END = "\e[m"

  Options = Struct.new(:only_matching, :recursive, :color)

  def initialize(regex, options)
    @regex = regex
    @options = options
    @highlight = options.color == "always" || (options.color == "auto" && $stdout.tty?)
    @any_line_matched = false
    @any_errors = false
  end

  # Returns grep's exit code: 0 if something matched, 1 if nothing did, 2 if something went wrong.
  def run(files)
    if files.empty? && @options.recursive
      search_tree(".", from_current_directory: true)
    elsif files.empty?
      $stdin.binmode
      search($stdin.read, nil)
    else
      show_names = files.length > 1
      files.each do |file|
        if File.directory?(file)
          if @options.recursive
            search_tree(file, from_current_directory: false)
          else
            error("#{file}: Is a directory")
          end
        else
          search_file(file, file, show_names)
        end
      end
    end

    $stdout.flush
    return 2 if @any_errors

    @any_line_matched ? 0 : 1
  end

  private

  # With -r, every match gets its file's path in front, even if only one file turns up.
  def search_tree(root, from_current_directory:)
    # Searching "." shows paths like grep does: fruits.txt, not ./fruits.txt.
    # A trailing slash on the directory is dropped, so dir/ gives dir/fruits.txt.
    name = root.dup
    name = name[0...-1] while name.length > 1 && name.end_with?("/")
    walk(root, from_current_directory ? "" : "#{name}/")
  end

  # Depth first, in name order.
  def walk(directory, prefix)
    entries = Dir.children(directory).sort
    entries.each do |entry|
      path = File.join(directory, entry)
      name = prefix + entry
      if File.directory?(path)
        walk(path, "#{name}/")
      elsif File.file?(path)
        search_file(path, name, true)
      end
    end
  rescue SystemCallError => e
    error("#{prefix}: #{e.message}")
  end

  def search_file(path, name, show_name)
    search(File.binread(path), show_name ? name : nil)
  rescue Errno::ENOENT
    error("#{name}: No such file or directory")
  rescue SystemCallError => e
    error("#{name}: #{e.message}")
  end

  def search(content, file_name)
    prefix = file_name.nil? ? "" : "#{file_name}:"
    split_lines(content).each do |line|
      chars = line.chars
      next if @regex.find(chars, 0).nil?

      @any_line_matched = true
      # Pieces are written separately so a binary file name never meets a UTF-8 line.
      if @options.only_matching
        matches_in(chars).each { |(from, to)| $stdout.write(prefix, paint(chars[from...to].join), "\n") }
      elsif @highlight
        $stdout.write(prefix, highlight_matches(chars), "\n")
      else
        $stdout.write(prefix, line, "\n")
      end
    end
  end

  # Every non-overlapping match in the line, left to right. Empty matches are
  # skipped over, since there's nothing in them to print or colour.
  def matches_in(chars)
    matches = []
    from = 0
    while from <= chars.length
      match = @regex.find(chars, from)
      break if match.nil?

      if match[1] == match[0]
        from = match[0] + 1
      else
        matches << match
        from = match[1]
      end
    end
    matches
  end

  def highlight_matches(chars)
    result = +""
    written = 0
    matches_in(chars).each do |(from, to)|
      result << chars[written...from].join << paint(chars[from...to].join)
      written = to
    end
    result << chars[written..].join
  end

  def paint(text)
    @highlight ? "#{HIGHLIGHT_START}#{text}#{HIGHLIGHT_END}" : text
  end

  # Lines split on \n. A newline at the very end finishes the last line rather
  # than starting a new one. Splitting happens on raw bytes; each line is then
  # read as UTF-8, so matching works on characters, not bytes.
  def split_lines(content)
    content = content.b
    lines = []
    start = 0
    while (newline = content.index("\n", start))
      lines << content.byteslice(start, newline - start)
      start = newline + 1
    end
    # Completely empty input still counts as one empty line, so a pattern like \d? can match it.
    lines << content.byteslice(start, content.bytesize - start) if start < content.bytesize || content.empty?
    lines.map { |line| line.force_encoding(Encoding::UTF_8) }
  end

  def error(message)
    $stdout.flush
    warn "grep: #{message}"
    @any_errors = true
  end
end
