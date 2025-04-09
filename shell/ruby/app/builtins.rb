# frozen_string_literal: true

require_relative "parser"

# Thrown by the exit builtin and caught by the main loop.
class ExitRequest < StandardError
  attr_reader :status

  def initialize(status)
    @status = status
    super("exit #{status}")
  end
end

# Looks through the directories in PATH.
module PathSearch
  def self.directories = ENV.fetch("PATH", "").split(File::PATH_SEPARATOR).reject(&:empty?)

  def self.executable_file?(path) = File.file?(path) && File.executable?(path)

  # Full path of the first executable called name in PATH, or nil.
  def self.find(name)
    directories.map { |dir| File.join(dir, name) }.find { |path| executable_file?(path) }
  end

  def self.starting_with(prefix)
    directories.flat_map do |dir|
      Dir.children(dir).select { |entry| entry.start_with?(prefix) && executable_file?(File.join(dir, entry)) }
    rescue SystemCallError
      [] # PATH often lists directories that don't exist
    end
  end
end

# The builtin commands. Each writes to the IO objects it is given.
class Builtins
  NAMES = %w[cd complete declare echo exit history jobs pwd type].freeze

  def initialize(shell)
    @shell = shell
  end

  # Where running name would land: a PATH search, unless it contains a slash.
  def locate(name)
    return PathSearch.find(name) unless name.include?("/")

    path = @shell.resolve(name)
    PathSearch.executable_file?(path) ? path : nil
  end

  def run(argv, out, err)
    name, *args = argv
    case name
    when "echo" then out.write("#{args.join(" ")}\n")
    when "exit" then raise ExitRequest, exit_status(args)
    when "pwd" then out.write("#{@shell.cwd}\n")
    when "cd" then cd(args, err)
    when "type" then type(args, out, err)
    when "history" then history(args, out, err)
    when "jobs" then @shell.jobs.report(out, include_running: true)
    when "complete" then complete(args, out, err)
    when "declare" then declare(args, out, err)
    end
  end

  private

  def exit_status(args)
    return 0 if args.empty?

    Integer(args[0], 10)
  rescue ArgumentError
    2
  end

  def type(names, out, err)
    names.each do |name|
      if NAMES.include?(name)
        out.write("#{name} is a shell builtin\n")
      elsif (location = locate(name))
        out.write("#{name} is #{location}\n")
      else
        err.write("#{name}: not found\n")
      end
    end
  end

  def cd(args, err)
    target = args.first || @shell.variable("HOME")
    return err.write("cd: HOME not set\n") if target.nil?

    # expand_path normalises without resolving symlinks, so pwd shows the path the
    # user went through.
    directory = @shell.resolve(target)
    if File.directory?(directory)
      @shell.change_directory(directory)
    elsif File.exist?(directory)
      err.write("cd: #{target}: Not a directory\n")
    else
      err.write("cd: #{target}: No such file or directory\n")
    end
  end

  def history(args, out, err)
    history = @shell.history
    return out.write(history.format(history.entries.length)) if args.empty?

    option = args[0]
    case option
    when "-r", "-w", "-a"
      file = args[1] || ENV["HISTFILE"]
      return err.write("history: #{option}: needs a file name\n") if file.nil?

      path = @shell.resolve(file)
      begin
        case option
        when "-r" then history.read_from(path)
        when "-w" then history.write_to(path)
        else history.append_unsaved_to(path)
        end
      rescue Errno::ENOENT
        err.write("history: #{file}: No such file or directory\n")
      rescue SystemCallError => e
        err.write("history: #{file}: #{e.message}\n")
      end
    when "-c"
      history.clear
    when /\A\d+\z/
      out.write(history.format(option.to_i))
    else
      err.write("history: #{option}: numeric argument required\n")
    end
  end

  def complete(args, out, err)
    scripts = @shell.completion_scripts
    option = args.first || "-p"
    names = args.drop(1)
    case option
    when "-C"
      return err.write("complete: usage: complete -C script name [name ...]\n") if names.length < 2

      names.drop(1).each { |name| scripts[name] = names[0] }
    when "-r"
      scripts.clear if names.empty?
      names.each { |name| scripts.delete(name) }
    when "-p"
      (names.empty? ? scripts.keys.sort : names).each do |name|
        if scripts.key?(name)
          out.write("complete -C '#{scripts[name]}' #{name}\n")
        else
          err.write("complete: #{name}: no completion specification\n")
        end
      end
    else
      err.write("complete: #{option}: invalid option\n")
    end
  end

  def declare(args, out, err)
    variables = @shell.variables
    if args.empty? || args == ["-p"]
      variables.keys.sort.each { |name| describe(name, out, err) }
    elsif args[0] == "-p"
      args.drop(1).each { |name| describe(name, out, err) }
    else
      args.each do |assignment|
        name, value = assignment.split("=", 2)
        if !Parser.valid_name?(name.to_s)
          err.write("declare: `#{assignment}': not a valid identifier\n")
        elsif assignment.include?("=")
          variables[name] = value
        else
          variables[name] = nil unless variables.key?(name) # declared, no value yet
        end
      end
    end
  end

  def describe(name, out, err)
    variables = @shell.variables
    if variables.key?(name)
      value = variables[name]
      out.write("declare -- #{name}#{value.nil? ? "" : "=\"#{escape(value)}\""}\n")
    elsif ENV.key?(name)
      out.write("declare -x #{name}=\"#{escape(ENV[name])}\"\n")
    else
      err.write("declare: #{name}: not found\n")
    end
  end

  def escape(value) = value.gsub(/[\\"$`]/) { |c| "\\#{c}" }
end
