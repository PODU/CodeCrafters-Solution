# frozen_string_literal: true

require_relative "acl"
require_relative "aof"
require_relative "bitmap_commands"
require_relative "client"
require_relative "errors"
require_relative "geo_commands"
require_relative "list_commands"
require_relative "pub_sub"
require_relative "rdb"
require_relative "replication"
require_relative "resp"
require_relative "server_commands"
require_relative "sorted_set_commands"
require_relative "stream_commands"
require_relative "string_commands"

# Routes each command to its handler, after the checks that apply to all of them.
#
# Locking: Ruby's Mutex is not re-entrant, so the database lock is taken in
# exactly one place per entry point (#handle, #watch, #exec, AOF replay,
# #load_snapshot, #execute_from_master, #disconnected). #execute and every
# handler run with it already held and never take it again.
class Commands
  # These change data, so they get copied to replicas and the AOF.
  WRITES = %w[SET DEL INCR RPUSH LPUSH LPOP XADD ZADD ZREM GEOADD SETBIT BITOP].to_h { |name| [name, true] }.freeze

  ALLOWED_WHILE_SUBSCRIBED = %w[SUBSCRIBE UNSUBSCRIBE PSUBSCRIBE PUNSUBSCRIBE PING QUIT RESET]
                             .to_h { |name| [name, true] }.freeze

  attr_reader :db, :config, :acl, :replication

  def initialize(db, config)
    @db = db
    @config = config
    @acl = Acl.new
    @replication = Replication.new(db, config)
    @pub_sub = PubSub.new
    @handlers = {}
    @aof = nil
    # While replaying the AOF, writes must not be appended to it all over again.
    @replaying = false

    ServerCommands.new(config, @replication).register(@handlers)
    StringCommands.new(db).register(@handlers)
    BitmapCommands.new(db).register(@handlers)
    ListCommands.new(db, method(:record_write)).register(@handlers)
    StreamCommands.new(db).register(@handlers)
    SortedSetCommands.new(db).register(@handlers)
    GeoCommands.new(db).register(@handlers)
    @pub_sub.register(@handlers)
    @acl.register(@handlers)
    @replication.register(@handlers)
  end

  # Loads the AOF when it's switched on, and the RDB snapshot otherwise.
  def restore_persisted_data
    if @config.append_only?
      replayer = Client.new(nil, true)
      @replaying = true
      begin
        @aof = Aof.open(@config) do |command|
          @db.synchronize { execute(replayer, command) }
        end
      ensure
        @replaying = false
      end
    else
      @db.synchronize do
        Rdb.load_file(File.join(@config.get("dir"), @config.get("dbfilename")), @db)
      rescue Rdb::FormatError => e
        warn("Couldn't read the RDB file: #{e.message}")
      end
    end
  end

  def load_snapshot(snapshot)
    @db.synchronize { Rdb.load_bytes(snapshot, @db) }
  end

  # Returns the encoded reply, or nil when nothing should be sent back.
  def handle(client, args)
    name = args[0].upcase

    return Resp.error("NOAUTH Authentication required.") if !client.authenticated && name != "AUTH"

    if client.subscribed? && !ALLOWED_WHILE_SUBSCRIBED.key?(name)
      return Resp.error("ERR Can't execute '#{args[0].downcase}': only (P|S)SUBSCRIBE / " \
                        "(P|S)UNSUBSCRIBE / PING / QUIT / RESET are allowed in this context")
    end

    case name
    when "MULTI"
      return Resp.error("ERR MULTI calls can not be nested") if client.in_transaction?

      client.queued_commands = []
      client.transaction_rejected = false
      return Resp::OK
    when "EXEC"
      return exec(client)
    when "DISCARD"
      return Resp.error("ERR DISCARD without MULTI") unless client.in_transaction?

      client.queued_commands = nil
      client.watched_versions.clear
      return Resp::OK
    when "WATCH"
      return watch(client, args)
    when "UNWATCH"
      client.watched_versions.clear
      return Resp::OK
    end

    if client.in_transaction?
      unless @handlers.key?(name)
        # Redis refuses the whole transaction once a command in it can't even be queued.
        client.transaction_rejected = true
        return Resp.error("ERR unknown command '#{args[0]}'")
      end
      client.queued_commands << args
      return Resp.simple("QUEUED")
    end

    @db.synchronize { execute(client, args) }
  end

  # Commands from our master: no auth, no transactions, and the caller decides what to reply.
  def execute_from_master(master, args)
    @db.synchronize { execute(master, args) }
  end

  def disconnected(client)
    @db.synchronize do
      @pub_sub.unsubscribe_all(client)
      @replication.forget(client)
    end
  end

  private

  def watch(client, args)
    return Resp.error("ERR WATCH inside MULTI is not allowed") if client.in_transaction?
    return Resp.error("ERR wrong number of arguments for 'watch' command") if args.size < 2

    @db.synchronize do
      args.drop(1).each { |key| client.watched_versions[key] = @db.version(key) }
    end
    Resp::OK
  end

  def exec(client)
    return Resp.error("ERR EXEC without MULTI") unless client.in_transaction?

    queued = client.queued_commands
    client.queued_commands = nil
    if client.transaction_rejected
      client.watched_versions.clear
      return Resp.error("EXECABORT Transaction discarded because of previous errors.")
    end

    @db.synchronize do
      # Any change to a watched key since WATCH, even setting it back to the
      # same value, means the transaction was built on stale data.
      stale = client.watched_versions.any? { |key, version| @db.version(key) != version }
      client.watched_versions.clear
      next Resp::NULL_ARRAY if stale

      # execute runs under the lock we already hold here; it never locks again.
      Resp.array(queued.map { |command| execute(client, command) || Resp::NULL_BULK })
    end
  end

  # Runs a single command. The caller must hold the database lock.
  def execute(client, args)
    name = args[0].upcase
    handler = @handlers[name]
    return Resp.error("ERR unknown command '#{args[0]}'") if handler.nil?

    begin
      reply = handler.call(client, args)
    rescue CommandError => e
      return Resp.error(e.message)
    rescue WrongArity, IndexError
      return Resp.error("ERR wrong number of arguments for '#{name.downcase}' command")
    rescue NotAnInteger
      return Resp.error("ERR value is not an integer or out of range")
    end

    record_write(args) if WRITES.key?(name) && !Resp.error?(reply)
    reply
  end

  # Hands a write to the AOF and to any replicas. The caller holds the database lock.
  def record_write(command)
    return if @replaying

    @aof&.append(command)
    @replication.propagate(command)
  end
end
