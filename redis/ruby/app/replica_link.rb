# frozen_string_literal: true

require "socket"
require_relative "client"
require_relative "replication"
require_relative "resp"

# The replica's side: connect to the master, do the handshake, then apply whatever it sends.
class ReplicaLink
  def initialize(master_host, master_port, our_port, commands)
    @master_host = master_host
    @master_port = master_port
    @our_port = our_port
    @commands = commands
  end

  def run
    socket = TCPSocket.new(@master_host, @master_port)
    socket.setsockopt(Socket::IPPROTO_TCP, Socket::TCP_NODELAY, 1)
    reader = RespReader.new(socket)

    # Each step waits for the master's answer before moving on.
    send_command(socket, "PING")
    reader.read_line
    send_command(socket, "REPLCONF", "listening-port", @our_port.to_s)
    reader.read_line
    send_command(socket, "REPLCONF", "capa", "psync2")
    reader.read_line
    send_command(socket, "PSYNC", "?", "-1")
    reader.read_line # +FULLRESYNC <id> <offset>
    # The same reader keeps any commands that arrived in the same packet as the snapshot.
    @commands.load_snapshot(reader.read_snapshot)

    follow_master(Client.new(socket, true), reader)
  rescue StandardError => e
    puts("Lost the connection to the master: #{e.message}")
  ensure
    socket&.close
  end

  private

  # From here on the master streams its writes. We apply them without replying,
  # except to GETACK, which asks how many bytes we've processed so far.
  def follow_master(master, reader)
    processed = 0
    loop do
      before = reader.bytes_read
      command = reader.read_command
      return if command.nil?

      if Replication.get_ack?(command)
        # The answer leaves out this GETACK itself, which is still being processed.
        master.send_reply(Resp.bulk_array(["REPLCONF", "ACK", processed.to_s]))
      elsif !command.empty?
        @commands.execute_from_master(master, command)
      end
      processed += reader.bytes_read - before
    end
  end

  def send_command(socket, *command)
    socket.write(Resp.bulk_array(command))
  end
end
