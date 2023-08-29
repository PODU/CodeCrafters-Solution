# frozen_string_literal: true

# Raised from inside a command. The message goes back to the client as an error reply.
class CommandError < StandardError
  def self.wrong_type
    new("WRONGTYPE Operation against a key holding the wrong kind of value")
  end
end

# A command was given too few (or an unusable number of) arguments.
class WrongArity < StandardError; end

# Text that should have been a 64-bit (or 32-bit) integer wasn't one.
class NotAnInteger < StandardError; end

# Text that should have been a floating point number wasn't one.
class NotAFloat < StandardError; end

# The other side sent something that isn't RESP.
class ProtocolError < StandardError; end
