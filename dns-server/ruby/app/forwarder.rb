# frozen_string_literal: true

require "socket"
require_relative "message"

# Passes questions on to another DNS server. That server only answers
# messages with a single question in them, so each question goes on its own.
class Forwarder
  # Clients usually give up after about two seconds, so leave time to answer them anyway.
  TIMEOUT = 1.0 # seconds

  def initialize(host, port)
    raise ArgumentError, "port out of range: #{port}" unless (0..0xFFFF).cover?(port)

    @host = host
    @port = port
  end

  # The upstream server's answers to one question, or nil if it never replied.
  def resolve(question, recursion_desired)
    # A fresh ID for each query, so a late reply to some earlier query can't be mistaken for this one.
    id = Random.rand(0x10000)
    header = Message::Header.new(id:, response: false, opcode: 0, authoritative: false, truncated: false,
                                 recursion_desired:, recursion_available: false, response_code: 0)
    bytes = Message.new(header, [question], [], [], []).to_bytes

    # Each query gets its own socket, so replies can't get mixed up between threads.
    socket = UDPSocket.new
    begin
      socket.send(bytes, 0, @host, @port)
      deadline = now + TIMEOUT
      while now < deadline
        # Stray packets don't get to stretch the wait past the deadline.
        return nil unless IO.select([socket], nil, nil, [deadline - now, 0.001].max)

        begin
          packet, = socket.recvfrom(4096)
          reply = Message.parse(packet)
        rescue Message::FormatError, Errno::ECONNRESET
          # Skip anything we can't read. On Windows, an ICMP "port unreachable"
          # for the query also turns up here, as ECONNRESET; keep waiting, as on Linux.
          next
        end
        return reply.answers if reply.header.response && reply.header.id == id
      end
      nil
    ensure
      socket.close
    end
  end

  private

  def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
end
