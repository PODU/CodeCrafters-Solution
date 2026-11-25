# frozen_string_literal: true

# Splits a SKILL.md into its YAML frontmatter and its body. The YAML is read as a
# flat map of strings, which is all skill metadata needs. It understands:
#   key: plain value         key: "double quoted\n"      key: 'single ''quoted'''
#   key: |                   key: >                       plain values that wrap
#     literal lines            folded lines                 onto indented lines
# Nested maps and lists are kept as their raw text.
module Frontmatter
  BYTE_ORDER_MARK = [0xFEFF].pack("U")
  ESCAPES = { "n" => "\n", "t" => "\t", "0" => "\0" }.freeze

  module_function

  # Returns [fields, body].
  def parse(text)
    normalized = text.gsub("\r\n", "\n")
    normalized = normalized[1..] if normalized.start_with?(BYTE_ORDER_MARK)
    lines = split_lines(normalized)
    return [{}, normalized.strip] if lines.empty? || lines[0].strip != "---" # no frontmatter: it's all body

    finish = (1...lines.length).find { |i| lines[i].strip == "---" }
    return [{}, normalized.strip] if finish.nil?

    body = lines[(finish + 1)..].join("\n").strip
    [parse_yaml(lines[1...finish]), body]
  end

  # Like Java's String.lines(): any line break, no trailing empty line.
  def split_lines(text)
    parts = text.split(/\r\n|\r|\n/, -1)
    parts.pop if !parts.empty? && parts[-1] == ""
    parts
  end

  def blank?(line)
    line.strip.empty?
  end

  def starts_with_space?(line)
    !line.empty? && line[0].match?(/\s/)
  end

  def parse_yaml(lines)
    fields = {}
    i = 0
    while i < lines.length
      line = lines[i]
      if blank?(line) || line.lstrip.start_with?("#") || starts_with_space?(line)
        i += 1 # blank, a comment, or stray indentation that belongs to nothing
        next
      end
      colon = line.index(":")
      if colon.nil? || colon <= 0
        i += 1
        next
      end
      key = line[0...colon].strip
      value = line[(colon + 1)..].strip
      i += 1

      # Gather the indented lines that continue this key.
      start = i
      i += 1 while i < lines.length && (blank?(lines[i]) || starts_with_space?(lines[i]))
      continuation = lines[start...i]

      fields[key] =
        if value.start_with?("|", ">")
          block_scalar(value.start_with?("|"), continuation)
        elsif value.start_with?('"')
          double_quoted(join_folded(value, continuation))
        elsif value.start_with?("'")
          single_quoted(join_folded(value, continuation))
        else
          strip_comment(join_folded(value, continuation))
        end
    end
    fields
  end

  # Plain and quoted values can wrap; the line breaks fold into single spaces.
  def join_folded(first, continuation)
    value = +first
    continuation.each do |line|
      next if blank?(line)

      value << " " unless value.empty?
      value << line.strip
    end
    value
  end

  # "|" keeps line breaks, ">" folds them into spaces. Either way, indentation is removed.
  def block_scalar(literal, lines)
    indent = lines.reject { |line| blank?(line) }.map { |line| line.length - line.lstrip.length }.min || 0
    value = +""
    lines.each do |line|
      content = blank?(line) ? "" : line[indent..]
      value << (literal || content.empty? ? "\n" : " ") unless value.empty?
      value << content
    end
    value.strip
  end

  def double_quoted(raw)
    value = +""
    i = 1
    while i < raw.length
      c = raw[i]
      break if c == '"'

      if c == "\\" && i + 1 < raw.length
        i += 1
        value << ESCAPES.fetch(raw[i], raw[i]) # \" \\ \/ and anything else stand for themselves
      else
        value << c
      end
      i += 1
    end
    value
  end

  def single_quoted(raw)
    value = +""
    i = 1
    while i < raw.length
      c = raw[i]
      if c == "'"
        if i + 1 < raw.length && raw[i + 1] == "'"
          value << "'" # '' is an escaped quote
          i += 2
          next
        end
        break
      end
      value << c
      i += 1
    end
    value
  end

  # In a plain value, " #" starts a comment.
  def strip_comment(value)
    hash = value.index(" #")
    (hash ? value[0...hash] : value).strip
  end
end
