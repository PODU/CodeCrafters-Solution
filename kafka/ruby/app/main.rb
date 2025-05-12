# frozen_string_literal: true

require_relative "broker"

PORT = 9092
DEFAULT_LOG_DIRECTORY = "/tmp/kraft-combined-logs"

# Takes log.dirs from server.properties, the same place a real broker looks.
def log_directory_from(properties_file)
  directories = DEFAULT_LOG_DIRECTORY
  if File.file?(properties_file)
    File.foreach(properties_file) do |line|
      line = line.strip
      next if line.empty? || line.start_with?("#", "!")

      key, value = line.split(/[=:]/, 2)
      directories = value.strip if value && key.strip == "log.dirs"
    end
  end
  # log.dirs can list several directories. We only ever use the first.
  directories.split(",").first.to_s.strip
end

$stdout.sync = true
log_directory = ARGV.empty? ? DEFAULT_LOG_DIRECTORY : log_directory_from(ARGV[0])
Broker.new(PORT, log_directory).run
