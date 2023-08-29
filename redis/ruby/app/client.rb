# frozen_string_literal: true

# Everything we track about one connection.
class Client
  attr_accessor :authenticated, :username, :queued_commands, :transaction_rejected,
                :acknowledged_offset

  # Key to the version it had when WATCH was called.
  attr_reader :watched_versions

  # Channels we're subscribed to, as an insertion-ordered set (the values are unused).
  attr_reader :channels

  # out can be nil for internal work like replaying the AOF, where nobody's listening.
  def initialize(out, authenticated)
    @out = out
    @authenticated = authenticated
    @username = "default"
    # Commands waiting for EXEC. Nil when we're not inside MULTI.
    @queued_commands = nil
    # Set when something sent during MULTI couldn't be queued, which dooms the EXEC.
    @transaction_rejected = false
    @watched_versions = {}
    @channels = {}
    # For a replica connected to us: how far into our stream it says it has got.
    @acknowledged_offset = 0
    @write_lock = Mutex.new
  end

  def in_transaction?
    !@queued_commands.nil?
  end

  def subscribed?
    !@channels.empty?
  end

  # Locked because other connections write here too, when they PUBLISH to a
  # channel we're in or when we're a replica receiving their writes.
  # Never called while already holding @write_lock, so the lock is never taken twice.
  def send_reply(bytes)
    return if @out.nil?

    @write_lock.synchronize { @out.write(bytes) }
  rescue IOError, SystemCallError
    # The reading side will notice the broken connection and clean up.
  end
end
