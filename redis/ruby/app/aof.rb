# frozen_string_literal: true

require "fileutils"
require_relative "resp"

# The append-only file: every write, in the same format clients send it, so it
# can be replayed after a restart. A manifest next to it says which file is the
# one currently being written to.
class Aof
  # Sets up the directory, manifest and file if they're missing, and replays
  # whatever is already there, yielding each command (the block takes the lock).
  def self.open(config, &replay)
    directory = File.join(config.get("dir"), config.get("appenddirname"))
    base_name = config.get("appendfilename")
    manifest = File.join(directory, "#{base_name}.manifest")

    if File.exist?(manifest)
      file_name = incremental_file_in(manifest, base_name)
    else
      FileUtils.mkdir_p(directory)
      file_name = "#{base_name}.1.incr.aof"
      File.binwrite(File.join(directory, file_name), "")
      File.binwrite(manifest, "file #{file_name} seq 1 type i\n")
    end

    path = File.join(directory, file_name)
    replay_from(path, &replay) if File.exist?(path)
    file = File.open(path, "ab")
    file.sync = true # like Java's FileChannel: every write goes straight to the OS
    new(file, config.get("appendfsync").casecmp?("always"))
  end

  # Manifest lines look like: file appendonly.aof.1.incr.aof seq 1 type i
  def self.incremental_file_in(manifest, base_name)
    found = nil
    File.binread(manifest).each_line do |line|
      words = line.strip.split(/\s+/)
      name = nil
      type = nil
      i = 0
      while i + 1 < words.size
        case words[i]
        when "file" then name = words[i + 1]
        when "type" then type = words[i + 1]
        end
        i += 2
      end
      found = name if type == "i" && !name.nil? # if there are several, the last one is the newest
    end
    found || "#{base_name}.1.incr.aof"
  end

  def self.replay_from(path)
    reader = RespReader.new(nil, File.binread(path))
    while (command = reader.read_command)
      yield command unless command.empty?
    end
  rescue EOFError
    # A crash can leave half a command at the end. Everything before it still counts.
  end

  def initialize(file, sync_every_write)
    @file = file
    @sync_every_write = sync_every_write
  end

  # Caller holds the database lock.
  def append(command)
    @file.write(Resp.bulk_array(command))
    # "always" means it must be on disk before the client hears back.
    @file.fsync if @sync_every_write
  end
end
