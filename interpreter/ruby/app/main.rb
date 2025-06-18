# frozen_string_literal: true

require_relative "lox/token"
require_relative "lox/errors"
require_relative "lox/numbers"
require_relative "lox/scanner"
require_relative "lox/ast"
require_relative "lox/parser"
require_relative "lox/ast_printer"
require_relative "lox/runtime"
require_relative "lox/resolver"
require_relative "lox/interpreter"

module Lox
  # The command line: tokenize, parse, evaluate or run a file.
  module CLI
    # Same exit codes as the book's jlox, which got them from sysexits.h.
    SYNTAX_ERROR = 65
    RUNTIME_ERROR = 70

    module_function

    def tokenize(source, out)
      reporter = Reporter.new
      Scanner.new(source, reporter).scan_tokens.each do |token|
        literal = case token.literal
                  when nil then "null"
                  when Float then Numbers.literal(token.literal)
                  else token.literal
                  end
        out << "#{token.type.to_s.upcase} #{token.lexeme} #{literal}"
      end
      reporter.had_error ? SYNTAX_ERROR : 0
    end

    def parse(source, out)
      reporter = Reporter.new
      expression = Parser.new(Scanner.new(source, reporter).scan_tokens, reporter).parse_expression
      return SYNTAX_ERROR if reporter.had_error

      out << AstPrinter.print(expression)
      0
    end

    def evaluate(source, out)
      reporter = Reporter.new
      expression = Parser.new(Scanner.new(source, reporter).scan_tokens, reporter).parse_expression
      return SYNTAX_ERROR if reporter.had_error

      begin
        value = Interpreter.new(out).evaluate(expression)
      rescue Lox::RuntimeError => e
        Reporter.runtime_error(e)
        return RUNTIME_ERROR
      end
      out << (value.is_a?(Float) ? Numbers.compact(value) : Interpreter.stringify(value))
      0
    end

    def run(source, out)
      reporter = Reporter.new
      program = Parser.new(Scanner.new(source, reporter).scan_tokens, reporter).parse_program
      return SYNTAX_ERROR if reporter.had_error

      interpreter = Interpreter.new(out)
      Resolver.new(interpreter, reporter).resolve(program)
      return SYNTAX_ERROR if reporter.had_error

      begin
        interpreter.execute_all(program)
      rescue Lox::RuntimeError => e
        Reporter.runtime_error(e)
        return RUNTIME_ERROR
      end
      0
    end

    COMMANDS = %w[tokenize parse evaluate run].freeze

    def main(argv)
      command, filename = argv
      unless filename
        warn "Usage: ./your_program.sh tokenize|parse|evaluate|run <filename>"
        return 1
      end
      unless COMMANDS.include?(command)
        warn "Unknown command: #{command}"
        return 1
      end

      begin
        source = File.read(filename, mode: "rb").force_encoding(Encoding::UTF_8)
      rescue SystemCallError => e
        warn "Error reading file: #{e.message}"
        return 1
      end

      out = []
      begin
        send(command, source, out)
      ensure
        # Whatever the program printed before failing still belongs on stdout.
        $stdout.binmode
        $stdout.write(out.map { |line| "#{line}\n" }.join.b)
        $stdout.flush
      end
    end
  end
end

exit(Lox::CLI.main(ARGV))
