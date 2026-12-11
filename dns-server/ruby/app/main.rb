# frozen_string_literal: true

require_relative "forwarder"
require_relative "server"

# The tester reads the logs as they come, so don't let them sit in a buffer.
$stdout.sync = true

# "1.2.3.4:53". The port is split off at the last colon.
def parse_address(address)
  colon = address.rindex(":")
  return [address, 53] if colon.nil?

  [address[0, colon], Integer(address[(colon + 1)..], 10)]
end

# ./your_program.sh [--resolver <ip>:<port>]
forwarder = nil
i = 0
while i < ARGV.length
  if ARGV[i] == "--resolver" && i + 1 < ARGV.length
    forwarder = Forwarder.new(*parse_address(ARGV[i + 1]))
    i += 2
  else
    warn "usage: ./your_program.sh [--resolver <ip>:<port>]"
    exit 1
  end
end

# PORT lets several servers run side by side locally. CodeCrafters always uses 2053.
port = Integer(ENV.fetch("PORT", "2053"), 10)

begin
  Server.new(forwarder).serve(port)
rescue SystemCallError, IOError => e
  warn "Server stopped: #{e.message}"
  exit 1
end
