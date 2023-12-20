# frozen_string_literal: true

require_relative "repository"
require_relative "trees"
require_relative "commits"
require_relative "clone"

$stdout.binmode # blobs must come out byte for byte, and lines end in "\n" everywhere

def print_tree(tree, names_only)
  out = Trees.parse(tree.content).map do |entry|
    if names_only
      entry.name + "\n".b
    else
      # The stored mode for a directory is 40000, but ls-tree pads it to six digits.
      "#{entry.mode.rjust(6, '0')} #{entry.type} #{entry.hash}\t".b + entry.name + "\n".b
    end
  end
  $stdout.write(out.join.b)
end

def cat_file(repository, flag, hash)
  object = repository.read(hash)
  case flag
  when "-t" then puts object.type
  when "-s" then puts object.content.bytesize
  when "-p"
    if object.type == "tree"
      print_tree(object, false)
    else
      $stdout.write(object.content) # no newline of our own: blob contents come out exactly as stored
    end
  else raise GitError, "unknown cat-file option #{flag}"
  end
end

# commit-tree <tree> [-p <parent>]... -m <message>
def commit_tree(repository, args)
  tree, *rest = args
  raise GitError, "commit-tree needs a tree" unless tree

  parents = []
  messages = []
  until rest.empty?
    flag = rest.shift
    next unless %w[-p -m].include?(flag)

    value = rest.shift or raise GitError, "#{flag} needs a value"
    (flag == "-p" ? parents : messages) << value
  end
  # Several -m flags become separate paragraphs, the way git does it.
  puts Commits.commit(repository, tree, parents, messages.join("\n\n"))
end

def main(args)
  if args.empty?
    warn "usage: ./your_program.sh <command> [<args>]"
    return 1
  end

  repository = Repository.new(Dir.pwd)
  command, *rest = args
  case command
  when "init"
    repository.init("main")
    puts "Initialized git directory"
  when "cat-file"
    cat_file(repository, rest[0], rest[1].to_s)
  when "hash-object"
    path = rest.last.to_s
    raise GitError, "could not open '#{path}' for reading" unless File.file?(path)

    content = File.binread(path)
    puts(rest[0] == "-w" ? repository.write("blob", content) : Repository.hash_object("blob", content))
  when "ls-tree"
    tree = repository.read(rest.last.to_s)
    raise GitError, "not a tree object" unless tree.type == "tree"

    print_tree(tree, rest[0] == "--name-only")
  when "write-tree"
    # An empty work tree still has a tree: the empty one, as in git.
    puts(Trees.write(repository, repository.work_tree) || repository.write("tree", ""))
  when "commit-tree"
    commit_tree(repository, rest)
  when "clone"
    url = rest[0] or raise GitError, "clone needs a repository URL"
    GitClone.new(url).into(File.expand_path(rest[1] || GitClone.default_directory_for(url)))
  else
    warn "Unknown command: #{command}"
    return 1
  end
  0
rescue GitError, SystemCallError => e
  warn "fatal: #{e.message}"
  128 # what git itself exits with on fatal errors
end

exit(main(ARGV))
