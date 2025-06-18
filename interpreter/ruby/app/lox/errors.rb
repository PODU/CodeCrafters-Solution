# frozen_string_literal: true

module Lox
  # An error while the program runs. The token gives the line number for the report.
  class RuntimeError < StandardError
    attr_reader :token

    def initialize(token, message)
      super(message)
      @token = token
    end
  end

  # Prints compile and runtime errors in the format the tests expect, and remembers whether there were any.
  class Reporter
    attr_reader :had_error

    def initialize
      @had_error = false
    end

    def error_at_line(line, message)
      report(line, "", message)
    end

    def error(token, message)
      where = token.type == :eof ? " at end" : " at '#{token.lexeme}'"
      report(token.line, where, message)
    end

    def self.runtime_error(error)
      $stderr.write("#{error.message}\n[line #{error.token.line}]\n")
    end

    private

    def report(line, where, message)
      $stderr.write("[line #{line}] Error#{where}: #{message}\n")
      @had_error = true
    end
  end
end
