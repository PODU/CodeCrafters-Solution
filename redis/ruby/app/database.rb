# frozen_string_literal: true

require_relative "errors"

# The keyspace. Like real Redis, only one command runs at a time: callers hold
# this object's lock (see #synchronize). Blocking commands #wait on its
# condition variable, and every change calls #notify_all so they can check again.
#
# Ruby's Mutex is not re-entrant, so only the outermost entry points
# (Commands#handle, #exec, #watch, replay, the replica link) take the lock.
class Database
  def initialize
    @values = {}
    @expires_at = {}
    # Bumped on every change to a key. WATCH remembers these, and EXEC compares.
    @versions = Hash.new(0)
    @lock = Mutex.new
    @changed = ConditionVariable.new
  end

  def self.now_ms
    Process.clock_gettime(Process::CLOCK_REALTIME, :millisecond)
  end

  def synchronize(&block)
    @lock.synchronize(&block)
  end

  # Releases the lock until notified or until `seconds` pass (nil = forever). Caller holds the lock.
  def wait(seconds = nil)
    @changed.wait(@lock, seconds)
  end

  def notify_all
    @changed.broadcast
  end

  # The value, or nil if the key is missing or has expired.
  def get(key)
    deadline = @expires_at[key]
    if deadline && deadline <= Database.now_ms
      @values.delete(key)
      @expires_at.delete(key)
    end
    @values[key]
  end

  # Same as get(key), but complains if the key holds some other kind of value.
  def get_typed(key, type)
    value = get(key)
    raise CommandError.wrong_type if !value.nil? && !value.is_a?(type)

    value
  end

  # Stores a value and leaves any expiry alone. SET clears it separately.
  def put(key, value)
    @values[key] = value
    touch(key)
  end

  def expire_at(key, deadline)
    if deadline.nil?
      @expires_at.delete(key)
    else
      @expires_at[key] = deadline
    end
  end

  def remove(key)
    existed = !get(key).nil?
    @values.delete(key)
    @expires_at.delete(key)
    touch(key) if existed
    existed
  end

  # Call after changing a value in place, like pushing onto a list.
  def touch(key)
    @versions[key] += 1
    notify_all
  end

  def version(key)
    @versions[key]
  end

  def keys
    @values.keys.reject { |key| get(key).nil? }
  end

  def type_of(key)
    case get(key)
    when nil then "none"
    when String then "string"
    when Array then "list"
    when ZSet then "zset"
    when Stream then "stream"
    else "unknown"
    end
  end
end
