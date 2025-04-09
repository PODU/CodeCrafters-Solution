# frozen_string_literal: true

require_relative "builtins"

# Everything started for one line. Its fate is decided by the last command.
class Pipeline
  STRAGGLER_GRACE = 0.2 # seconds the rest get once the last command is done

  # waiters are Process.detach threads, one per program. last is the thread (a waiter
  # or a builtin's thread) whose end means the line is done, or nil if it already ran.
  # held_output is a background job's stdout, passed on to ours by release_output.
  def initialize(waiters, last, last_pid, held_output = nil)
    @waiters = waiters
    @last = last
    @last_pid = last_pid
    @held_output = held_output
  end

  # Lets a background job's output through, once its `[1] 1234` line is out.
  def release_output
    held = @held_output or return
    Thread.new do
      IO.copy_stream(held, $stdout)
    rescue IOError, SystemCallError
      # nobody is reading our output any more
    ensure
      held.close
    end
  end

  def finished? = @last.nil? || !@last.alive?

  def wait
    @last&.join
    # `tail -f f | head -n 5` would hang if we waited for tail, which only notices that
    # head is gone on its next write. So the rest get a moment, then they're stopped.
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + STRAGGLER_GRACE
    @waiters.each do |waiter|
      waiter.join([deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC), 0].max)
    end
    stop_stragglers
  end

  def stop_stragglers
    @waiters.each do |waiter|
      next unless waiter.alive?

      begin
        Process.kill("TERM", waiter.pid)
      rescue SystemCallError
        # it exited in the meantime
      end
      waiter.join
    end
  end

  # `[1] 1234` shows the last program, or the shell itself for an all-builtin job.
  def pid = @last_pid || @waiters.last&.pid || Process.pid
end

# Starts programs and builtins and connects them with pipes.
class Runner
  # In a pipeline each part is really a subshell, so these can't affect the shell.
  ONLY_MEANINGFUL_IN_THE_SHELL = %w[cd exit].freeze

  def initialize(shell, builtins)
    @shell = shell
    @builtins = builtins
  end

  def start(commands, background)
    count = commands.length
    pipes = Array.new(count - 1) { IO.pipe }
    waiters = []
    last = nil
    last_pid = nil
    held_output = nil
    inline = count == 1 && !background

    commands.each_with_index do |command, i|
      stdin = i.positive? ? pipes[i - 1][0] : nil
      stdout = i < count - 1 ? pipes[i][1] : nil
      targets = open_redirections(command)
      program = program_for(command) if targets

      if program
        # A background job's output goes through us, so it can't beat its `[1] 1234`
        # line: the program is already running by the time spawn returns.
        if background && i == count - 1 && !targets[1]
          held_output, stdout = IO.pipe
        end
        pid = spawn(command, program, targets, stdin, stdout, background && i.zero?)
        [stdin, stdout].compact.each(&:close)
        if pid
          waiter = Process.detach(pid)
          waiters << waiter
          last, last_pid = waiter, pid if i == count - 1
        end
        next
      end

      # Builtins never read stdin. Closing the reading end makes the writer get
      # SIGPIPE, which is how `ls | type exit` stays quiet.
      stdin&.close
      if inline
        run_internally(command, targets, nil, in_subshell: false)
      else
        thread = Thread.new { run_internally(command, targets, stdout, in_subshell: true) }
        last = thread if i == count - 1
      end
    end
    Pipeline.new(waiters, last, last_pid, held_output)
  end

  private

  def program_for(command)
    return nil if command.argv.empty? || Builtins::NAMES.include?(command.argv[0])

    @builtins.locate(command.argv[0])
  end

  # Creates or truncates every target up front, like a shell does before running
  # anything. After that every writer appends, so `cmd > f 2> f` doesn't overwrite
  # itself. Returns { 1 => path, 2 => path }, or nil after complaining.
  def open_redirections(command)
    command.redirections.each_with_object({}) do |redirection, targets|
      path = @shell.resolve(redirection.target)
      begin
        File.open(path, redirection.append ? "a" : "w") {}
      rescue SystemCallError
        $stderr.write("#{redirection.target}: #{describe_open_failure(path)}\n")
        return nil
      end
      targets[redirection.fd] = path
    end
  end

  def describe_open_failure(path)
    return "Is a directory" if File.directory?(path)

    File.directory?(File.dirname(path)) ? "Permission denied" : "No such file or directory"
  end

  def spawn(command, program, targets, stdin, stdout, background_first)
    options = { chdir: @shell.cwd }
    options[:in] = stdin || (background_first ? File::NULL : $stdin)
    options[:out] = targets[1] ? [targets[1], "a"] : (stdout || $stdout)
    options[:err] = [targets[2], "a"] if targets[2]
    # argv[0] stays as typed, so the program sees its own short name.
    Process.spawn([program, command.argv[0]], *command.argv.drop(1), **options)
  rescue SystemCallError => e
    $stderr.write("#{command.argv[0]}: #{e.message}\n")
    nil
  end

  # Runs a builtin, or reports an unknown command, which obeys 2> just the same.
  def run_internally(command, targets, sink, in_subshell:)
    return if targets.nil? || command.argv.empty?

    out = targets[1] ? File.open(targets[1], "a") : (sink || $stdout)
    err = targets[2] ? File.open(targets[2], "a") : $stderr
    name = command.argv[0]
    if !Builtins::NAMES.include?(name)
      err.write("#{name}: command not found\n")
    elsif !(in_subshell && ONLY_MEANINGFUL_IN_THE_SHELL.include?(name))
      @builtins.run(command.argv, out, err)
    end
  rescue Errno::EPIPE, IOError
    # whoever was reading has gone away
  ensure
    out.close if out && out != $stdout && !out.closed?
    err.close if err && err != $stderr && !err.closed?
    sink.close if sink && !sink.closed?
  end
end

# Background job bookkeeping.
class JobTable
  Job = Struct.new(:number, :pipeline, :command)

  def initialize
    @jobs = []
    @lock = Mutex.new # `jobs` can run on a pipeline's thread
  end

  # One above the newest job's number, so numbers free up as jobs finish.
  def add(pipeline, command)
    @lock.synchronize do
      number = @jobs.empty? ? 1 : @jobs.last.number + 1
      @jobs << Job.new(number, pipeline, command)
      number
    end
  end

  # Prints finished jobs, and running ones too for the jobs builtin, then forgets the finished.
  def report(out, include_running:)
    @lock.synchronize do
      @jobs = @jobs.each_with_index.filter_map do |job, i|
        marker = { 0 => "+", 1 => "-" }.fetch(@jobs.length - 1 - i, " ")
        if job.pipeline.finished?
          out.write(format("[%d]%s  %-24s%s\n", job.number, marker, "Done", job.command))
          job.pipeline.stop_stragglers
          nil
        else
          out.write(format("[%d]%s  %-24s%s &\n", job.number, marker, "Running", job.command)) if include_running
          job
        end
      end
    end
  end
end
