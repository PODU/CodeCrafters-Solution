# frozen_string_literal: true

require "fileutils"
require_relative "repository"
require_relative "git_index"

# Tree objects: a directory listing of names, modes and the hashes of what they point to.
module Trees
  DIRECTORY = "40000"
  FILE = "100644"
  EXECUTABLE = "100755"
  SYMLINK = "120000"
  SUBMODULE = "160000"

  # One line of a tree. Names are binary strings: they're bytes, not necessarily UTF-8.
  Entry = Struct.new(:mode, :name, :hash) do
    def tree? = mode == DIRECTORY

    # What ls-tree calls the object the entry points to.
    def type
      case mode
      when DIRECTORY then "tree"
      when SUBMODULE then "commit"
      else "blob"
      end
    end
  end

  module_function

  # Entries are "<mode> <name>\0<20 raw hash bytes>", back to back with no separators.
  def parse(content)
    content = content.b
    entries = []
    position = 0
    while position < content.bytesize
      space = content.index(" ", position)
      nul = space && content.index("\0", space)
      raise GitError, "malformed tree object" if nul.nil? || nul + 21 > content.bytesize

      entries << Entry.new(content[position...space], content[(space + 1)...nul], content[nul + 1, 20].unpack1("H*"))
      position = nul + 21
    end
    entries
  end

  def serialize(entries)
    # Git sorts by name, but compares a directory as if its name ended in "/".
    # So "foo.txt" sorts before the directory "foo", because '.' comes before '/'.
    entries.sort_by { |e| e.tree? ? "#{e.name}/".b : e.name.b }
           .map { |e| "#{e.mode} ".b + e.name.b + "\0".b + [e.hash].pack("H*") }
           .join.b
  end

  # Snapshots a directory as a tree, writing blobs and subtrees as it goes.
  # Returns nil for a directory with nothing to store: Git can't record empty directories.
  def write(repository, directory)
    entries = Dir.children(directory).filter_map do |name|
      next if name == ".git"

      path = File.join(directory, name)
      if File.symlink?(path)
        Entry.new(SYMLINK, name.b, repository.write("blob", File.readlink(path)))
      elsif File.directory?(path)
        subtree = write(repository, path)
        subtree && Entry.new(DIRECTORY, name.b, subtree)
      else
        # Windows has no execute bit, and git ignores it there too.
        executable = !Gem.win_platform? && File.stat(path).mode.anybits?(0o100)
        Entry.new(executable ? EXECUTABLE : FILE, name.b, repository.write("blob", File.binread(path)))
      end
    end
    return nil if entries.empty?

    repository.write("tree", serialize(entries))
  end

  # Recreates a tree's files under a directory, and records each one for the
  # index. Used by clone to check out the work tree.
  def checkout(repository, tree_hash, directory, prefix, checked_out)
    FileUtils.mkdir_p(directory)
    parse(repository.read(tree_hash).content).each do |entry|
      name = entry.name.dup.force_encoding(Encoding::UTF_8)
      target = File.join(directory, name)
      path = prefix.b + entry.name
      case entry.mode
      when DIRECTORY
        checkout(repository, entry.hash, target, path + "/".b, checked_out)
      when SUBMODULE
        FileUtils.mkdir_p(target) # a submodule: just leave an empty directory
        checked_out << IndexEntry.new(path, entry.mode, entry.hash, 0)
      else
        content = repository.read(entry.hash).content
        if entry.mode == SYMLINK
          File.symlink(content, target)
        else
          File.binwrite(target, content)
          File.chmod(0o755, target) if entry.mode == EXECUTABLE
        end
        checked_out << IndexEntry.new(path, entry.mode, entry.hash, content.bytesize)
      end
    end
  end
end
