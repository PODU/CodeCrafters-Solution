# frozen_string_literal: true

require "socket"
require_relative "client"
require_relative "replica_link"
require_relative "resp"

# Accepts connections and gives each one its own thread.
class Server
  def initialize(config, commands)
    @config = config
    @commands = commands
  end

  def run
    # TCPServer sets SO_REUSEADDR, which stops "address already in use" when the tester restarts us.
    listener = TCPServer.new("0.0.0.0", @config.port)

    # Start listening first, then go and find the master.
    replica_of = @config.replica_of
    unless replica_of.nil?
      host, port = replica_of.strip.split(/\s+/)
      link = ReplicaLink.new(host, Integer(port, 10), @config.port, @commands)
      Thread.new { link.run }
    end

    loop do
      socket = listener.accept
      Thread.new(socket) { |connection| serve(connection) }
    end
  ensure
    listener&.close
  end

  private

  def serve(socket)
    client = nil
    socket.setsockopt(Socket::IPPROTO_TCP, Socket::TCP_NODELAY, 1)
    client = Client.new(socket, @commands.acl.passwordless_login?)
    reader = RespReader.new(socket)
    while (command = reader.read_command)
      next if command.empty?

      reply = @commands.handle(client, command)
      client.send_reply(reply) unless reply.nil?
    end
  rescue IOError, SystemCallError, ProtocolError
    # A client vanishing mid-command is routine. Just let it go.
  rescue StandardError => e
    warn("Dropping a connection after an unexpected error: #{e.class}: #{e.message}")
  ensure
    @commands.disconnected(client) unless client.nil?
    begin
      socket.close
    rescue IOError, SystemCallError
      nil
    end
  end
end
