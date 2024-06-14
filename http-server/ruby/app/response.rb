# frozen_string_literal: true

require "stringio"
require "zlib"

# An HTTP response, built up and then written out in one go.
class Response
  REASONS = {
    200 => "OK",
    201 => "Created",
    400 => "Bad Request",
    403 => "Forbidden",
    404 => "Not Found",
    405 => "Method Not Allowed",
    413 => "Content Too Large",
    431 => "Request Header Fields Too Large",
    500 => "Internal Server Error",
    501 => "Not Implemented",
    505 => "HTTP Version Not Supported"
  }.freeze

  attr_reader :status

  def initialize(status)
    @status = status
    @headers = {}
    @body = "".b
  end

  # text comes from the request, held as ISO-8859-1 (one char per byte), so its raw bytes
  # are exactly what the client sent. Encoding to UTF-8 would turn each non-ASCII byte into two.
  def self.text(text)
    new(200).body("text/plain", text.b)
  end

  def header(name, value)
    @headers[name] = value
    self
  end

  def body(content_type, content)
    @headers["Content-Type"] = content_type
    @body = content
    self
  end

  # Compresses the body with gzip. Content-Length, added when writing, then gives the compressed size.
  def gzip
    compressed = StringIO.new("".b)
    Zlib::GzipWriter.wrap(compressed) { |writer| writer.write(@body) }
    @body = compressed.string
    @headers["Content-Encoding"] = "gzip"
    self
  end

  def body?
    !@body.empty?
  end

  # A response to HEAD gets the same headers as GET would, but no body.
  def write_to(io, include_body)
    head = +"HTTP/1.1 #{@status} #{REASONS.fetch(@status, "Unknown")}\r\n"
    @headers.each { |name, value| head << "#{name}: #{value}\r\n" }
    # Content-Length is always sent, even when it's 0. Without it, a client on a
    # kept-alive connection can't tell where this response ends and the next begins.
    head << "Content-Length: #{@body.bytesize}\r\n"
    head << "\r\n"
    io.write(include_body ? head.b + @body : head.b)
  end
end
