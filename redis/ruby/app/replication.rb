# frozen_string_literal: true

require_relative "database"
require_relative "errors"
require_relative "numbers"
require_relative "resp"

# The master's side of replication: handshakes, forwarding writes, and WAIT.
class Replication
  REPLICATION_ID = "8371b4fb1155b71f4a04d3e1bc3e18c4a990aeeb"

  # A snapshot of an empty database, sent to every new replica. Taken from real Redis 7.2.
  # (unpack1("m") is Base64; the base64 library is no longer a default gem.)
  EMPTY_SNAPSHOT = "UkVESVMwMDEx+glyZWRpcy12ZXIFNy4yLjD6CnJlZGlzLWJpdHPAQPoFY3RpbWXCbQi8ZfoIdXNlZC1tZW3C" \
                   "sMQQAPoIYW9mLWJhc2XAAP/wbjv+wP9aog==".unpack1("m").b.freeze

  GET_ACK = Resp.bulk_array(%w[REPLCONF GETACK *]).freeze

  def self.get_ack?(command)
    command.size >= 2 && command[0].casecmp?("REPLCONF") && command[1].upcase == "GETACK"
  end

  def initialize(db, config)
    @db = db
    @replica = !config.replica_of.nil?
    @replicas = []
    # How many bytes we've streamed to replicas since starting up.
    @offset = 0
  end

  def register(handlers)
    handlers["REPLCONF"] = method(:replconf)
    handlers["PSYNC"] = method(:psync)
    handlers["WAIT"] = method(:wait_for_replicas)
  end

  def info
    "# Replication\r\n" \
      "role:#{@replica ? 'slave' : 'master'}\r\n" \
      "connected_slaves:#{@replicas.size}\r\n" \
      "master_replid:#{REPLICATION_ID}\r\n" \
      "master_repl_offset:#{@offset}\r\n"
  end

  # Caller holds the database lock.
  def propagate(command)
    return if @replicas.empty?

    encoded = Resp.bulk_array(command)
    @replicas.each { |replica| replica.send_reply(encoded) }
    @offset += encoded.bytesize
  end

  # Caller holds the database lock.
  def forget(client)
    @replicas.delete(client)
  end

  private

  def replconf(client, args)
    if args.fetch(1).casecmp?("ACK")
      # A replica answering our GETACK. WAIT might be waiting for exactly this.
      client.acknowledged_offset = Numbers.parse_long(args.fetch(2))
      @db.notify_all
      return nil
    end
    Resp::OK # listening-port and capa are only informational
  end

  # We always do a full resync: say so, then send the whole (empty) snapshot.
  def psync(client, _args)
    @replicas << client
    Resp.concat([
                  Resp.simple("FULLRESYNC #{REPLICATION_ID} #{@offset}"),
                  "$#{EMPTY_SNAPSHOT.bytesize}\r\n".b,
                  EMPTY_SNAPSHOT
                ])
  end

  # WAIT numreplicas timeout: how many replicas have everything we've sent so far?
  # Runs with the database lock held; Database#wait releases it while blocked.
  def wait_for_replicas(_client, args)
    wanted = Numbers.parse_int(args.fetch(1))
    timeout_millis = Numbers.parse_long(args.fetch(2))

    # Nothing's been written yet, so every replica is trivially up to date.
    return Resp.integer(@replicas.size) if @offset.zero? || @replicas.empty?

    target = @offset
    @replicas.each { |replica| replica.send_reply(GET_ACK) }
    @offset += GET_ACK.bytesize

    deadline = timeout_millis.zero? ? nil : Database.now_ms + timeout_millis
    while caught_up(target) < wanted
      if deadline.nil?
        @db.wait
      else
        remaining = deadline - Database.now_ms
        break if remaining <= 0

        @db.wait(remaining / 1000.0)
      end
    end
    Resp.integer(caught_up(target))
  end

  def caught_up(target)
    @replicas.count { |replica| replica.acknowledged_offset >= target }
  end
end
