# frozen_string_literal: true

require_relative "errors"
require_relative "resp"

# Commands about the server itself rather than any data.
class ServerCommands
  def initialize(config, replication)
    @config = config
    @replication = replication
  end

  def register(handlers)
    handlers["PING"] = method(:ping)
    handlers["ECHO"] = ->(_client, args) { Resp.bulk(args.fetch(1)) }
    handlers["CONFIG"] = method(:config)
    handlers["INFO"] = ->(_client, _args) { Resp.bulk(@replication.info) }
    # redis-cli asks for command docs when it connects. An empty answer keeps it happy.
    handlers["COMMAND"] = ->(_client, _args) { Resp::EMPTY_ARRAY }
  end

  private

  def ping(client, args)
    return Resp.bulk_array(["pong", args.size > 1 ? args[1] : ""]) if client.subscribed?

    args.size > 1 ? Resp.bulk(args[1]) : Resp.simple("PONG")
  end

  def config(_client, args)
    unless args.fetch(1).casecmp?("GET")
      raise CommandError, "ERR CONFIG subcommand '#{args[1]}' isn't supported"
    end

    pairs = []
    args.drop(2).each do |name|
      value = @config.get(name)
      next if value.nil?

      pairs << name << value
    end
    Resp.bulk_array(pairs)
  end
end
