# frozen_string_literal: true

require "socket"
require_relative "message"

# Listens for DNS queries over UDP and answers each one on its own thread.
class Server
  # Handed out when there's no upstream server, or it had nothing for us.
  PLACEHOLDER_ADDRESS = [8, 8, 8, 8].pack("C4").freeze
  PLACEHOLDER_TTL = 60
  NOT_IMPLEMENTED = 4
  FORMAT_ERROR = 1

  # forwarder is nil to answer everything ourselves.
  def initialize(forwarder)
    @forwarder = forwarder
  end

  def serve(port)
    socket = UDPSocket.new
    socket.bind("0.0.0.0", port)
    puts "Listening on UDP port #{port}"
    loop do
      begin
        request, (_, client_port, _, client_ip) = socket.recvfrom(4096)
      rescue Errno::ECONNRESET
        # Windows reports an ICMP "port unreachable" for an earlier reply as an
        # error on the next read. It says nothing about this read, so carry on.
        next
      end
      # Forwarding can take a while, so don't make other clients wait behind it.
      Thread.new { respond(socket, request, client_ip, client_port) }
    end
  ensure
    socket&.close
  end

  # Builds the reply to one request, or returns nil when it's too broken to reply to.
  def answer(request)
    begin
      query = Message.parse(request)
    rescue Message::FormatError
      # We can still say "format error", as long as there's an ID to reply to.
      return nil if request.bytesize < 2

      return reply(request.unpack1("n"), 0, false, FORMAT_ERROR, [], [])
    end

    header = query.header
    return nil if header.response # someone sent us a reply; answering it could start an endless back-and-forth

    if header.opcode != 0
      # Only standard queries (opcode 0) are supported.
      return reply(header.id, header.opcode, header.recursion_desired, NOT_IMPLEMENTED, query.questions, [])
    end

    # Ask about every question at once, so that several questions take no
    # longer than one. The answers still go out in question order.
    pending = query.questions.map do |question|
      Thread.new do
        Thread.current.report_on_exception = false # value re-raises it below instead
        answers_for(question, header.recursion_desired)
      end
    end
    answers = pending.flat_map do |thread|
      thread.value
    rescue StandardError
      raise IOError, "couldn't resolve a question"
    end
    reply(header.id, 0, header.recursion_desired, 0, query.questions, answers)
  end

  private

  def respond(socket, request, client_ip, client_port)
    reply = answer(request)
    socket.send(reply, 0, client_ip, client_port) unless reply.nil?
  rescue SystemCallError, IOError => e
    warn "Couldn't answer /#{client_ip}:#{client_port}: #{e.message}"
  end

  def answers_for(question, recursion_desired)
    unless @forwarder.nil?
      upstream = @forwarder.resolve(question, recursion_desired)
      return upstream unless upstream.nil? || upstream.empty?
    end
    # Nobody to ask, or they didn't know: answer A questions with a fixed address.
    if question.type == Message::TYPE_A && question.question_class == Message::CLASS_IN
      return [Message::ResourceRecord.new(question.name, Message::TYPE_A, Message::CLASS_IN,
                                          PLACEHOLDER_TTL, PLACEHOLDER_ADDRESS)]
    end
    []
  end

  def reply(id, opcode, recursion_desired, response_code, questions, answers)
    header = Message::Header.new(id:, response: true, opcode:, authoritative: false, truncated: false,
                                 recursion_desired:, recursion_available: false, response_code:)
    Message.new(header, questions, answers, [], []).to_bytes
  end
end
