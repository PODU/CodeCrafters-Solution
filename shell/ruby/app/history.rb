# frozen_string_literal: true

# Command history in memory, and syncing it with a file.
class History
  attr_reader :entries

  def initialize
    @entries = []
    @saved = 0 # entries before this index are already on disk, so -a skips them
  end

  def add(line) = @entries << line

  def clear
    @entries.clear
    @saved = 0
  end

  # The most recent entries, numbered from 1 over the whole history.
  def format(limit)
    start = [@entries.length - limit, 0].max
    (start...@entries.length).map { |i| Kernel.format("%5d  %s\n", i + 1, @entries[i]) }.join
  end

  def read_from(path)
    File.read(path, encoding: "UTF-8").each_line(chomp: true) do |line|
      @entries << line unless line.strip.empty?
    end
  end

  def write_to(path)
    File.write(path, @entries.map { |e| "#{e}\n" }.join)
    @saved = @entries.length
  end

  def append_unsaved_to(path)
    File.open(path, "a") { |f| f.write(@entries[@saved..].map { |e| "#{e}\n" }.join) }
    @saved = @entries.length
  end

  # A missing HISTFILE just means starting with no history.
  def load_at_startup(path)
    begin
      read_from(path)
    rescue SystemCallError
      # normal on a first run; the file gets created on the way out
    end
    @saved = @entries.length
  end
end
