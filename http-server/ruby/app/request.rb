# frozen_string_literal: true

# One parsed HTTP/1.x request. Header names are stored in lower case, since they're case-insensitive.
#
# Request text is kept as ISO-8859-1 strings, so every byte maps to exactly one character
# and nothing a client sends can be an invalid string.
class Request
  # The request was malformed. status is the error to answer with, usually 400.
  class BadRequest < StandardError
    attr_reader :status

    def initialize(status, message)
      super(message)
      @status = status
    end
  end

  MAX_LINE = 8 * 1024
  MAX_HEADERS = 100
  MAX_BODY = 16 * 1024 * 1024

  # A Content-Length past a signed 64-bit number, or a chunk size past a signed
  # 32-bit one, is malformed (400) rather than merely too big (413).
  MAX_CONTENT_LENGTH = 2**63 - 1
  CHUNK_SIZE_RANGE = -(2**31)..(2**31 - 1)

  # The characters stripped from around header names, values and chunk sizes.
  LEADING_WHITESPACE = /\A[\t\n\v\f\r\x1C-\x1F ]+/
  TRAILING_WHITESPACE = /[\t\n\v\f\r\x1C-\x1F ]+\z/

  attr_reader :http_method, :target, :version, :headers, :body

  def initialize(http_method, target, version, headers, body)
    @http_method = http_method
    @target = target
    @version = version
    @headers = headers
    @body = body
  end

  def header(name)
    headers[name.downcase]
  end

  # The path part of the target, without any "?query".
  def path
    question = target.index("?")
    question.nil? ? target : target[0, question]
  end

  # Should the connection stay open after this request? HTTP/1.1 keeps it
  # open unless told "close", and HTTP/1.0 closes it unless told "keep-alive".
  def keep_alive?
    tokens = (header("Connection") || "").downcase
    return tokens.include?("keep-alive") if version == "HTTP/1.0"

    !tokens.include?("close")
  end

  def self.strip(text)
    text.sub(LEADING_WHITESPACE, "").sub(TRAILING_WHITESPACE, "")
  end

  # Reads the next request, or returns nil if the client closed the connection cleanly between requests.
  def self.read(io)
    request_line = read_line(io)
    # Some clients send stray blank lines between requests, and RFC 9112 says to skip them.
    request_line = read_line(io) while request_line&.empty?
    return nil if request_line.nil?

    # A regexp, not " ", so that doubled spaces give empty parts instead of being squeezed.
    parts = request_line.split(/ /)
    if parts.length != 3 || parts[0].empty? || parts[1].empty?
      raise BadRequest.new(400, "bad request line: #{request_line}")
    end

    version = parts[2]
    unless version == "HTTP/1.1" || version == "HTTP/1.0"
      raise BadRequest.new(505, "unsupported version #{version}")
    end

    headers = {}
    loop do
      line = read_line(io)
      raise BadRequest.new(400, "connection closed in the middle of the headers") if line.nil?
      break if line.empty? # a blank line ends the headers
      raise BadRequest.new(431, "too many headers") if headers.size >= MAX_HEADERS

      colon = line.index(":")
      raise BadRequest.new(400, "bad header line: #{line}") if colon.nil? || colon.zero?

      name = strip(line[0, colon]).downcase
      value = strip(line[(colon + 1)..])
      # A repeated header is the same as one header with the values joined by commas.
      headers.merge!(name => value) { |_, first, second| "#{first}, #{second}" }
    end

    new(parts[0], parts[1], version, headers, read_body(io, headers))
  end

  def self.read_body(io, headers)
    transfer_encoding = headers["transfer-encoding"]
    unless transfer_encoding.nil?
      unless transfer_encoding.casecmp?("chunked")
        raise BadRequest.new(501, "unsupported transfer encoding #{transfer_encoding}")
      end

      return read_chunked(io)
    end

    content_length = headers["content-length"]
    return "".b if content_length.nil?
    raise BadRequest.new(400, "bad Content-Length: #{content_length}") unless content_length.match?(/\A[+-]?\d+\z/)

    length = content_length.to_i
    if length.negative? || length > MAX_CONTENT_LENGTH
      raise BadRequest.new(400, "bad Content-Length: #{content_length}")
    end
    raise BadRequest.new(413, "body too big") if length > MAX_BODY

    body = io.read(length)
    if body.nil? || body.bytesize < length
      raise BadRequest.new(400, "connection closed before the whole body arrived")
    end

    body
  end

  # Chunked bodies are a series of "<size in hex>\r\n<data>\r\n", ending with a chunk of size 0.
  def self.read_chunked(io)
    body = "".b
    loop do
      size_line = read_line(io)
      raise BadRequest.new(400, "connection closed in the middle of a chunked body") if size_line.nil?

      hex = strip(size_line.partition(";").first) # chunk extensions can follow the size; they're ignored
      raise BadRequest.new(400, "bad chunk size: #{size_line}") unless hex.match?(/\A[+-]?\h+\z/)

      size = hex.to_i(16)
      raise BadRequest.new(400, "bad chunk size: #{size_line}") unless CHUNK_SIZE_RANGE.cover?(size)
      raise BadRequest.new(413, "body too big") if size.negative? || body.bytesize + size > MAX_BODY

      if size.zero?
        # Optional trailer headers follow the last chunk, up to a blank line.
        loop do
          trailer = read_line(io)
          break if trailer.nil? || trailer.empty?
        end
        return body
      end

      chunk = io.read(size)
      raise BadRequest.new(400, "connection closed in the middle of a chunk") if chunk.nil? || chunk.bytesize < size

      body << chunk
      read_line(io) # the CRLF after each chunk's data
    end
  end

  # Reads one line, without its line ending. Lines should end in CRLF, but a bare
  # LF is accepted too. Returns nil at the end of the stream if nothing was read.
  def self.read_line(io)
    # One byte more than the limit, so an over-long line shows up as a missing LF.
    line = io.gets("\n", MAX_LINE + 1)
    return nil if line.nil?

    unless line.end_with?("\n")
      raise BadRequest.new(431, "line too long") if line.bytesize > MAX_LINE

      raise BadRequest.new(400, "connection closed in the middle of a line")
    end

    line.delete_suffix("\n").delete_suffix("\r").force_encoding(Encoding::ISO_8859_1)
  end

  private_class_method :read_body, :read_chunked, :read_line
end
