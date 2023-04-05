# frozen_string_literal: true

require_relative "grep"

USAGE = "Usage: ./your_program.sh [-E] [-o] [-r] [--color=WHEN] PATTERN [FILE...]"

def fail_usage(message)
  warn "grep: #{message}" unless message.nil?
  warn USAGE
  exit 2
end

def main(args)
  options = Grep::Options.new(false, false, "never")
  pattern = nil
  files = []
  options_over = false

  i = 0
  while i < args.length
    arg = args[i]
    if options_over || !arg.start_with?("-") || arg == "-"
      if pattern.nil?
        pattern = arg
      else
        files << arg
      end
    elsif arg == "--"
      options_over = true
    elsif arg.start_with?("--color")
      color = arg.start_with?("--color=") ? arg.delete_prefix("--color=") : "auto"
      fail_usage("invalid argument '#{color}' for '--color'") unless %w[always never auto].include?(color)
      options.color = color
    elsif arg == "-e" && i + 1 < args.length
      i += 1
      pattern = args[i]
    else
      # Short flags can be bunched together, as in -oE.
      arg[1..].each_char do |flag|
        case flag
        when "E" then nil # extended syntax is the only kind we speak
        when "o" then options.only_matching = true
        when "r" then options.recursive = true
        else fail_usage("invalid option -- '#{flag}'")
        end
      end
    end
    i += 1
  end
  fail_usage(nil) if pattern.nil?

  begin
    regex = Regex.compile(pattern)
  rescue PatternError => e
    warn "grep: #{e.message}"
    exit 2
  end

  $stdout.binmode
  begin
    exit Grep.new(regex, options).run(files)
  rescue SystemStackError
    # The matcher recurses once per character it walks over, so a very long line can run
    # out of stack. Raise RUBY_THREAD_VM_STACK_SIZE if that ever matters.
    $stdout.flush
    warn "grep: line too long for the matcher (stack exhausted)"
    exit 2
  end
end

main(ARGV)
