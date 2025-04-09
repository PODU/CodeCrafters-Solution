# frozen_string_literal: true

require_relative "builtins"
require_relative "completer"
require_relative "editor"
require_relative "history"
require_relative "parser"
require_relative "runner"

# The read-eval-print loop, plus the state that builtins are allowed to change.
class Shell
  PROMPT = "$ "

  attr_reader :history, :jobs, :variables, :completion_scripts, :cwd

  def initialize
    @history = History.new
    @jobs = JobTable.new
    @variables = {} # a nil value means declared without a value
    @completion_scripts = {}
    @cwd = Dir.pwd
    @builtins = Builtins.new(self)
    @runner = Runner.new(self, @builtins)
    @editor = LineEditor.new(@history, Completer.new(self))
  end

  def run
    history_file = ENV["HISTFILE"]
    @history.load_at_startup(resolve(history_file)) if history_file

    status = 0
    begin
      loop do
        @jobs.report($stdout, include_running: false)
        line = @editor.read_line(PROMPT)
        break if line.nil?
        next if line.strip.empty?

        @history.add(line)
        execute(line)
      end
    rescue ExitRequest => e
      status = e.status
    end

    if history_file
      begin
        @history.append_unsaved_to(resolve(history_file))
      rescue SystemCallError
        # on the way out there's nobody left to tell
      end
    end
    status
  end

  # Shell variables win, then the environment.
  def variable(name) = @variables[name] || ENV[name]

  # Lexically normalised, symlinks untouched. A leading ~ here is a literal name, not
  # a home directory, so it mustn't reach expand_path on its own.
  def resolve(path) = File.expand_path(path.start_with?("~") ? "./#{path}" : path, @cwd)

  def change_directory(directory)
    @cwd = directory
    Dir.chdir(directory)
  end

  private

  def execute(line)
    parsed = Parser.parse(line) { |name| variable(name) }
    return if parsed.commands.empty?

    pipeline = @runner.start(parsed.commands, parsed.background)
    if parsed.background
      command = line.strip.delete_suffix("&").strip
      number = @jobs.add(pipeline, command)
      $stdout.write("[#{number}] #{pipeline.pid}\n")
      pipeline.release_output
    else
      pipeline.wait
    end
  rescue Parser::SyntaxError => e
    $stderr.write("#{e.message}\n")
  end
end

$stdout.sync = true
$stderr.sync = true
# Ctrl-C goes to the whole foreground process group. It should stop the running
# command and leave the shell alone. A handler, unlike ignoring it, resets on exec.
trap("INT") {}
exit(Shell.new.run)
