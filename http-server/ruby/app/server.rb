# frozen_string_literal: true

require "socket"
require_relative "request"
require_relative "response"
require_relative "routes"

# Accepts TCP connections and serves HTTP requests on them, one thread per connection.
class Server
  # How long, in seconds, a kept-alive connection may sit idle before we close it.
  IDLE_TIMEOUT = 30

  def initialize(routes)
    @routes = routes
  end

  def serve(port)
    server = Socket.new(:INET, :STREAM)
    # The tester restarts the program often. Without SO_REUSEADDR, binding
    # can fail while the previous run's sockets are still winding down.
    server.setsockopt(:SOCKET, :REUSEADDR, true)
    server.bind(Addrinfo.tcp("0.0.0.0", port))
    server.listen(Socket::SOMAXCONN)
    puts "Listening on port #{port}"
    loop do
      socket, = server.accept
      Thread.new { handle_connection(socket) }
    end
  ensure
    server&.close
  end

  private

  def handle_connection(socket)
    socket.binmode
    # Any read that waits longer than this raises IO::TimeoutError.
    socket.timeout = IDLE_TIMEOUT
    loop do
      begin
        request = Request.read(socket)
      rescue Request::BadRequest => e
        Response.new(e.status).header("Connection", "close").write_to(socket, true)
        return
      end
      return if request.nil? # the client hung up

      keep_alive = request.keep_alive?
      response = begin
        handled = @routes.handle(request)
        handled.gzip if handled.body? && Routes.accepts_gzip?(request)
        handled
      rescue SystemCallError, IOError => e
        warn "Error handling #{request.http_method} #{request.target.encode(Encoding::UTF_8)}: #{e.message}"
        Response.new(500)
      end
      if !keep_alive
        response.header("Connection", "close")
      elsif request.version == "HTTP/1.0"
        response.header("Connection", "keep-alive") # 1.0 clients need to be told it stays open
      end
      response.write_to(socket, request.http_method != "HEAD")
      return unless keep_alive
    end
  rescue IO::TimeoutError
    # Nothing came in for a while, so let the connection go.
  rescue SystemCallError, IOError
    # The client went away mid-request or mid-response. Nothing to tell them.
  ensure
    socket.close
  end
end
