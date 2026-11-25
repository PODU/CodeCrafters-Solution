# frozen_string_literal: true

require "fileutils"
require "json"
require "open3"
require "pathname"
require "timeout"

# The file and shell tools: their specifications for the model, and what they do when called.
class Tools
  BASH_TIMEOUT_SECONDS = 120
  MAX_OUTPUT = 100_000
  PATH_DESCRIPTION = "Absolute path, or a path relative to the agent's current working directory."

  # Adds {"type": "function", "function": {...}} and returns its "parameters" schema to fill in.
  def self.function(tools, name, description)
    parameters = { "type" => "object", "properties" => {} }
    tools << { "type" => "function",
               "function" => { "name" => name, "description" => description, "parameters" => parameters } }
    parameters
  end

  def self.string_property(parameters, name, description)
    parameters["properties"][name] = { "type" => "string", "description" => description }
  end

  def self.required(parameters, *names)
    parameters["required"] = names
  end

  # A required argument as text. Non-string values are passed on as their JSON.
  def self.text(arguments, field)
    value = arguments.is_a?(Hash) ? arguments[field] : nil
    raise ArgumentError, "missing required argument: #{field}" if value.nil?

    value.is_a?(String) ? value : JSON.generate(value, quirks_mode: true)
  end

  # JsonNode.asText(""): scalars as text, anything else as "".
  def self.as_text(value)
    case value
    when String then value
    when Integer, Float, true, false then value.to_s
    else ""
    end
  end

  # JsonNode.asInt(0): numbers truncate, numeric strings parse, anything else is 0.
  def self.as_int(value)
    case value
    when Integer then value
    when Float then value.finite? ? value.truncate : 0
    when String then Integer(value.strip, 10, exception: false) || Float(value.strip, exception: false)&.then { |f| f.finite? ? f.truncate : 0 } || 0
    when true then 1
    else 0
    end
  end

  def initialize(working_directory, language_server)
    @working_directory = working_directory
    @language_server = language_server # nil when there's no server to keep in sync
  end

  def add_specifications(tools)
    read = Tools.function(tools, "Read", "Read and return the contents of a file")
    Tools.string_property(read, "file_path", PATH_DESCRIPTION)
    Tools.required(read, "file_path")

    write = Tools.function(tools, "Write", "Write content to a file")
    Tools.string_property(write, "file_path", PATH_DESCRIPTION)
    Tools.string_property(write, "content", "The content to write to the file")
    Tools.required(write, "file_path", "content")

    bash = Tools.function(tools, "Bash", "Execute a shell command")
    Tools.string_property(bash, "command", "The command to execute")
    Tools.required(bash, "command")

    return if @language_server.nil?

    lsp = Tools.function(tools, "LSP", "Returns raw language-server results with file URIs and zero-based UTF-16 ranges.")
    lsp["properties"]["operation"] = { "type" => "string", "enum" => %w[goToDefinition findReferences] }
    Tools.string_property(lsp, "filePath", PATH_DESCRIPTION)
    lsp["properties"]["line"] = { "type" => "integer", "minimum" => 1, "description" => "1-based line number of the symbol." }
    lsp["properties"]["character"] = {
      "type" => "integer", "minimum" => 1,
      "description" => "1-based character offset in UTF-16 code units (same as character count for ASCII)."
    }
    Tools.required(lsp, "operation", "filePath", "line", "character")
  end

  # Runs one of these tools, or returns nil if the name isn't one of them.
  def run(name, arguments)
    case name.downcase
    when "read" then read(path(arguments, "file_path"))
    when "write" then write(path(arguments, "file_path"), Tools.text(arguments, "content"))
    when "bash" then bash(Tools.text(arguments, "command"))
    when "lsp"
      return "Error: no language server is configured" if @language_server.nil?

      field = ->(key) { arguments.is_a?(Hash) ? arguments[key] : nil }
      @language_server.navigate(Tools.text(arguments, "operation"), path(arguments, "filePath"),
                                Tools.as_int(field.call("line")), Tools.as_int(field.call("character")))
    end
  end

  private

  # The contents exactly as they are, so the model can quote them.
  def read(file)
    File.binread(file).force_encoding(Encoding::UTF_8).scrub
  rescue Errno::ENOENT
    "Error: file not found: #{file}"
  end

  def write(file, content)
    FileUtils.mkdir_p(File.dirname(file))
    File.binwrite(file, content)
    # The file is saved first, so the server is told about what's really on disk.
    @language_server&.file_written(file, content)
    "Wrote #{content.bytesize} bytes to #{file}"
  end

  # Runs the command with bash in the working directory. stdout and stderr come back together.
  def bash(command)
    # popen2e gives the command one pipe for both streams, so their order is kept.
    Open3.popen2e("bash", "-c", command, chdir: @working_directory) do |stdin, output, wait|
      stdin.close # commands can't wait on our stdin
      reader = Thread.new { output.read } # so a chatty command can't fill the pipe and stall
      unless wait.join(BASH_TIMEOUT_SECONDS)
        begin
          Process.kill("KILL", wait.pid)
        rescue Errno::ESRCH
          nil
        end
        partial = reader.join(1) ? reader.value : ""
        return "#{truncate(decode(partial))}\nError: command timed out after #{BASH_TIMEOUT_SECONDS} seconds"
      end
      result = truncate(decode(reader.value))
      status = wait.value
      code = status.exitstatus || (128 + status.termsig.to_i) # killed by a signal, reported the way a shell would
      return result if code.zero?

      result + (result.empty? || result.end_with?("\n") ? "" : "\n") + "Exit code: #{code}"
    end
  end

  def decode(bytes)
    bytes.to_s.dup.force_encoding(Encoding::UTF_8).scrub
  end

  def truncate(output)
    return output if output.length <= MAX_OUTPUT

    "#{output[0, MAX_OUTPUT]}\n... (output truncated, #{output.length - MAX_OUTPUT} more characters)"
  end

  def path(arguments, field)
    text = Tools.text(arguments, field)
    # Resolved lexically like Java's Path.resolve(...).normalize(); no "~" expansion.
    File.expand_path(Pathname.new(text).absolute? ? text : File.join(@working_directory, text))
  end
end
