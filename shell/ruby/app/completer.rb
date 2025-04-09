# frozen_string_literal: true

require "open3"
require_relative "builtins"

# Decides what pressing TAB should do. Showing the result is the line editor's job.
class Completer
  CHARS_TO_ESCAPE = " \t'\"\\$&|<>;()*?#`!"

  # replacement is the new text for line[word_start...cursor], or nil. Then choices
  # holds what the user could pick from, and it's empty when nothing matched.
  Completion = Struct.new(:word_start, :replacement, :choices)

  # Works out which word the cursor is on, reading quotes and escapes on the way.
  class WordUnderCursor
    attr_reader :earlier, :text, :start, :after_redirection

    def initialize(before_cursor)
      @earlier = []
      @start = 0
      @after_redirection = false
      current = +""
      quote = nil
      chars = before_cursor.chars
      i = 0
      while i < chars.length
        c = chars[i]
        following = chars[i + 1]
        if quote == "'"
          if c == "'"
            quote = nil
          else
            current << c
          end
        elsif quote == '"'
          if c == '"'
            quote = nil
          elsif c == "\\" && following && "\"\\$`".include?(following)
            current << following
            i += 1
          else
            current << c
          end
        elsif ["'", '"'].include?(c)
          quote = c
        elsif c == "\\" && following
          current << following
          i += 1
        elsif c.match?(/\s/)
          finish_word(current, i + 1)
        elsif ["|", "&"].include?(c)
          finish_word(current, i + 1)
          @earlier = [] # a new command starts here
          @after_redirection = false
        elsif c == ">"
          finish_word(current, i + 1)
          @after_redirection = true
        else
          current << c
        end
        i += 1
      end
      @text = current
    end

    def command_position? = @earlier.empty? && !@after_redirection
    def command = @earlier.first || ""
    def previous = @earlier.last || ""

    private

    def finish_word(current, next_start)
      unless current.empty?
        @earlier << current.dup unless @after_redirection
        @after_redirection = false
        current.clear
      end
      @start = next_start
    end
  end

  def initialize(shell)
    @shell = shell
  end

  def complete(line, cursor)
    word = WordUnderCursor.new(line[0...cursor])
    if word.command_position? && !word.text.include?("/")
      names = PathSearch.starting_with(word.text) + Builtins::NAMES.select { |n| n.start_with?(word.text) }
      return choose(word, "", names.to_h { |n| [n, false] }, escape: true)
    end
    script = word.after_redirection ? nil : @shell.completion_scripts[word.command]
    if script && !word.command_position?
      candidates = run_script(script, word, line, cursor).reject { |c| c.strip.empty? }
      # Scripts answer with exact text, so it goes in as is.
      return choose(word, "", candidates.to_h { |c| [c, false] }, escape: false)
    end
    complete_filename(word)
  end

  private

  def complete_filename(word)
    slash = word.text.rindex("/")
    directory_part = slash ? word.text[0..slash] : ""
    prefix = slash ? word.text[(slash + 1)..] : word.text
    home = @shell.variable("HOME")
    directory = if directory_part.start_with?("~/") && home
                  File.join(home, directory_part[2..])
                else
                  @shell.resolve(directory_part.empty? ? "." : directory_part)
                end
    candidates = {}
    begin
      Dir.each_child(directory) do |entry|
        candidates[entry] = File.directory?(File.join(directory, entry)) if entry.start_with?(prefix)
      end
    rescue SystemCallError
      # an unreadable or missing directory has nothing to offer
    end
    choose(word, directory_part, candidates, escape: true)
  end

  def run_script(script, word, line, cursor)
    # bash's calling convention: the command, the word being completed and the word
    # before it. For `git <TAB>` the word before it is `git` itself.
    env = { "COMP_LINE" => line, "COMP_POINT" => line[0...cursor].bytesize.to_s }
    output, = Open3.capture2(env, script, word.command, word.text, word.previous,
                             chdir: @shell.cwd, err: File::NULL) # stdin: empty
    output.lines(chomp: true)
  rescue SystemCallError
    [] # a broken script is the same as having no suggestions
  end

  # One match is completed in full, several are completed as far as they agree, and
  # otherwise the user has a choice to make. candidates maps name => directory?.
  def choose(word, directory_part, candidates, escape:)
    names = candidates.keys.sort
    return Completion.new(word.start, nil, []) if names.empty?

    if names.length == 1
      ending = candidates[names[0]] ? "/" : " "
      return Completion.new(word.start, render(directory_part + names[0], escape) + ending, [])
    end

    typed = word.text[directory_part.length..]
    common = common_prefix(names.first, names.last)
    if common.length > typed.length && common.start_with?(typed)
      return Completion.new(word.start, render(directory_part + common, escape), [])
    end

    Completion.new(word.start, nil, names.map { |n| candidates[n] ? "#{n}/" : n })
  end

  # In sorted order the first and last names differ the most, so what they share,
  # everything in between shares too.
  def common_prefix(first, last)
    length = 0
    length += 1 while length < first.length && length < last.length && first[length] == last[length]
    first[0...length]
  end

  def render(text, escape)
    return text unless escape

    text.chars.map { |c| CHARS_TO_ESCAPE.include?(c) ? "\\#{c}" : c }.join
  end
end
