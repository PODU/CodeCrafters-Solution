# frozen_string_literal: true

require_relative "routes"
require_relative "server"

# The tester reads "Listening on port ..." from stdout, so don't let it sit in a buffer.
$stdout.sync = true

# ./your_program.sh [--directory <dir>]
directory = nil
i = 0
while i < ARGV.length
  if ARGV[i] == "--directory" && i + 1 < ARGV.length
    directory = ARGV[i + 1]
    i += 2
  else
    warn "usage: ./your_program.sh [--directory <dir>]"
    exit 1
  end
end

# PORT lets several servers run side by side locally. CodeCrafters always uses 4221.
port = Integer(ENV.fetch("PORT", "4221"), 10)

begin
  Server.new(Routes.new(directory)).serve(port)
rescue SystemCallError, IOError => e
  warn "Server stopped: #{e.message}"
  exit 1
end
