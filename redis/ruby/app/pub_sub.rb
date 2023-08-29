# frozen_string_literal: true

require_relative "errors"
require_relative "resp"

class PubSub
  def initialize
    # channel => insertion-ordered set of clients ({client => true})
    @subscribers = {}
  end

  def register(handlers)
    handlers["SUBSCRIBE"] = method(:subscribe)
    handlers["UNSUBSCRIBE"] = method(:unsubscribe)
    handlers["PUBLISH"] = method(:publish)
  end

  # Caller holds the database lock.
  def unsubscribe_all(client)
    client.channels.keys.each { |channel| leave(client, channel) }
  end

  private

  # One confirmation per channel, all sent back together.
  def subscribe(client, args)
    channels = args.drop(1)
    raise WrongArity if channels.empty?

    confirmations = channels.map do |channel|
      client.channels[channel] = true
      (@subscribers[channel] ||= {})[client] = true
      confirmation("subscribe", channel, client)
    end
    Resp.concat(confirmations)
  end

  def unsubscribe(client, args)
    # With no channels named, it means every channel we're in.
    channels = args.size > 1 ? args.drop(1) : client.channels.keys
    if channels.empty?
      return Resp.array([Resp.bulk("unsubscribe"), Resp::NULL_BULK, Resp.integer(0)])
    end

    confirmations = channels.map do |channel|
      leave(client, channel)
      confirmation("unsubscribe", channel, client)
    end
    Resp.concat(confirmations)
  end

  def publish(_client, args)
    channel = args.fetch(1)
    message = Resp.bulk_array(["message", channel, args.fetch(2)])
    listeners = @subscribers[channel] || {}
    listeners.each_key { |listener| listener.send_reply(message) }
    Resp.integer(listeners.size)
  end

  def leave(client, channel)
    client.channels.delete(channel)
    listeners = @subscribers[channel]
    return if listeners.nil?

    listeners.delete(client)
    @subscribers.delete(channel) if listeners.empty?
  end

  def confirmation(kind, channel, client)
    Resp.array([Resp.bulk(kind), Resp.bulk(channel), Resp.integer(client.channels.size)])
  end
end
