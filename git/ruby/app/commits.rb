# frozen_string_literal: true

require_relative "repository"

# Commit objects are plain text: headers, a blank line, then the message.
module Commits
  AUTHOR = "CodeCrafters Ruby <ruby@codecrafters.io>"

  module_function

  def commit(repository, tree, parents, message)
    # Seconds since the epoch and the local UTC offset, like "1700000000 +0530".
    now = Time.now
    when_ = "#{now.to_i} #{now.strftime('%z')}"
    text = +"tree #{tree}\n"
    parents.each { |parent| text << "parent #{parent}\n" }
    text << "author #{AUTHOR} #{when_}\ncommitter #{AUTHOR} #{when_}\n\n#{message}"
    text << "\n" unless text.end_with?("\n") # git always ends the message with a newline
    repository.write("commit", text)
  end

  # The tree a commit points to, from its first line: "tree <hash>".
  def tree_of(repository, commit_hash)
    commit = repository.read(commit_hash)
    raise GitError, "#{commit_hash} is a #{commit.type}, not a commit" unless commit.type == "commit"

    first_line = commit.content.each_line.first.to_s
    raise GitError, "commit #{commit_hash} has no tree" unless first_line.start_with?("tree ")

    first_line.delete_prefix("tree ").strip
  end
end
