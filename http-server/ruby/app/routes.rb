# frozen_string_literal: true

require "fileutils"
require_relative "request"
require_relative "response"

# The endpoints:
#   GET  /                  200, empty
#   GET  /echo/{text}       the text back, as text/plain
#   GET  /user-agent        the User-Agent header back
#   GET  /files/{name}      a file from the --directory
#   POST /files/{name}      saves the body as a file in the --directory
# HEAD works wherever GET does.
class Routes
  # A q value as a decimal number, like "1", "0.8", "1." or "5e-1".
  Q_VALUE = /\A[+-]?(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?[fFdD]?\z/

  # directory is nil when --directory wasn't given.
  def initialize(directory)
    @directory = directory && File.absolute_path(directory)
    # Files must sit strictly inside the directory, so they must start with this.
    @inside_prefix = @directory && (@directory.end_with?("/") ? @directory : "#{@directory}/")
  end

  def handle(request)
    path = request.path
    method = request.http_method == "HEAD" ? "GET" : request.http_method

    if path == "/"
      return method == "GET" ? Response.new(200) : not_allowed("GET, HEAD")
    end
    if path.start_with?("/echo/")
      return method == "GET" ? Response.text(path.delete_prefix("/echo/")) : not_allowed("GET, HEAD")
    end
    if path == "/user-agent"
      return not_allowed("GET, HEAD") unless method == "GET"

      return Response.text(request.header("User-Agent") || "")
    end
    if path.start_with?("/files/") && @directory
      name = path.delete_prefix("/files/")
      return case method
             when "GET" then read_file(name)
             when "POST" then write_file(name, request.body)
             else not_allowed("GET, HEAD, POST")
             end
    end
    Response.new(404)
  end

  # Picks gzip if the client's Accept-Encoding lists it, like "deflate, gzip;q=0.8".
  # A q of 0 means "not this one".
  def self.accepts_gzip?(request)
    accepted = request.header("Accept-Encoding")
    return false if accepted.nil?

    accepted.split(",").each do |entry|
      coding, *parameters = entry.split(";")
      next unless Request.strip(coding.to_s).downcase == "gzip"

      parameters.each do |parameter|
        parameter = Request.strip(parameter).downcase
        next unless parameter.start_with?("q=")

        q = parameter.delete_prefix("q=")
        return q.match?(Q_VALUE) && q.to_f.positive?
      end
      return true
    end
    false
  end

  private

  def read_file(name)
    file = resolve(name)
    return Response.new(404) unless file && File.file?(file)

    begin
      Response.new(200).body("application/octet-stream", File.binread(file))
    rescue Errno::ENOENT # deleted just now
      Response.new(404)
    end
  end

  def write_file(name, content)
    file = resolve(name)
    return Response.new(403) if file.nil? || File.directory?(file)

    FileUtils.mkdir_p(File.dirname(file))
    File.binwrite(file, content)
    Response.new(201)
  end

  # Maps a name from the URL to a file in the directory. Returns nil for
  # names that would escape it, like "../../etc/passwd".
  def resolve(name)
    decoded = percent_decode(name)
    return nil if decoded.nil? || decoded.empty? || decoded.include?("\0")

    # absolute_path normalizes "." and ".." but, unlike expand_path, leaves "~" alone.
    file = File.absolute_path(decoded, @directory)
    file.start_with?(@inside_prefix) ? file : nil
  end

  # Turns %2F and friends back into characters. Returns nil if an escape is broken.
  # Names without escapes go through the UTF-8 decode too, or a raw "é" would become "Ã©".
  def percent_decode(text)
    return nil if text.match?(/%(?!\h\h)/)

    text.b.gsub(/%(\h\h)/) { Regexp.last_match(1).hex.chr }.force_encoding(Encoding::UTF_8).scrub
  end

  def not_allowed(allowed)
    Response.new(405).header("Allow", allowed)
  end
end
