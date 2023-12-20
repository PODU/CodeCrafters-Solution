# frozen_string_literal: true

require "digest/sha1"
require "fileutils"
require "zlib"

# A failure that ends the program the way git does: "fatal: ..." and exit 128.
class GitError < StandardError; end

GitObject = Struct.new(:type, :content)

# The .git directory, and the object database inside it. Every object is stored
# as its own zlib-compressed file, named after the SHA-1 of "<type> <size>\0<content>".
class Repository
  attr_reader :work_tree, :git_dir

  def initialize(work_tree)
    @work_tree = work_tree
    @git_dir = File.join(work_tree, ".git")
  end

  def self.with_header(type, content)
    "#{type} #{content.bytesize}\0".b + content.b
  end

  # The hash an object would get, without storing it.
  def self.hash_object(type, content)
    Digest::SHA1.hexdigest(with_header(type, content))
  end

  def init(branch = "main")
    %w[objects refs/heads refs/tags].each { |dir| FileUtils.mkdir_p(File.join(git_dir, dir)) }
    File.binwrite(File.join(git_dir, "HEAD"), "ref: refs/heads/#{branch}\n")
  end

  # Stores an object, if it isn't already there, and returns its hash in hex.
  def write(type, content)
    stored = self.class.with_header(type, content)
    hash = Digest::SHA1.hexdigest(stored)
    path = object_path(hash)
    unless File.exist?(path)
      FileUtils.mkdir_p(File.dirname(path))
      # Write somewhere else first and move it into place, so a crash can't leave half an object behind.
      temporary = File.join(File.dirname(path), "tmp_obj_#{Process.pid}_#{hash[2..]}")
      File.binwrite(temporary, Zlib::Deflate.deflate(stored))
      File.rename(temporary, path)
    end
    hash
  end

  # Returns nil if there's no such object.
  def find(hash)
    path = object_path(hash)
    return nil if hash.length < 3 || !File.file?(path)

    stored = begin
      Zlib::Inflate.inflate(File.binread(path))
    rescue Zlib::Error
      raise GitError, "object #{hash} is corrupt"
    end
    header, content = stored.b.split("\0", 2)
    raise GitError, "object #{hash} is corrupt" if content.nil?

    GitObject.new(header.split(" ", 2).first, content)
  end

  def read(hash)
    find(hash) or raise GitError, "Not a valid object name #{hash}"
  end

  def write_ref(name, hash)
    ref = File.join(git_dir, name)
    FileUtils.mkdir_p(File.dirname(ref))
    File.binwrite(ref, "#{hash}\n")
  end

  private

  # The first two hex digits become a directory, so no one directory ends up with millions of files.
  def object_path(hash)
    File.join(git_dir, "objects", hash[0, 2].to_s, hash[2..].to_s)
  end
end
