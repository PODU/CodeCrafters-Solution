# frozen_string_literal: true

require "digest/sha1"
require_relative "repository"

# One checked-out file. The path uses "/" separators and is relative to the work tree.
IndexEntry = Struct.new(:path, :mode, :hash, :size)

# Writes .git/index, the staging area, after a checkout. Without it, real git
# thinks every file was deleted. Format: https://git-scm.com/docs/index-format (version 2).
module GitIndex
  module_function

  def write(repository, entries)
    sorted = entries.sort_by { |entry| entry.path.b }
    out = "DIRC".b + [2, sorted.size].pack("NN")
    sorted.each do |entry|
      path = entry.path.b
      # ctime, mtime, device, inode are left at zero. Git sees the stat data
      # doesn't match, checks the contents instead, and fills it in.
      out << ("\0" * 24).b
      out << [entry.mode.to_i(8), 0, 0, entry.size & 0xFFFFFFFF].pack("NNNN") # mode, uid, gid, size
      out << [entry.hash].pack("H*")
      out << [[path.bytesize, 0xFFF].min].pack("n")
      out << path
      # Each entry is NUL-padded to a multiple of 8 bytes, with at least one NUL.
      out << ("\0" * (8 - ((62 + path.bytesize) % 8))).b
    end
    out << Digest::SHA1.digest(out) # the file ends with a checksum of everything before it
    File.binwrite(File.join(repository.git_dir, "index"), out)
  end
end
