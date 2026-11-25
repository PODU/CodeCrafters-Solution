# frozen_string_literal: true

# Only needed for the LSP extension.
# The course doesn't supply a Ruby client, so this one mirrors the supplied
# clients for other languages: it talks to the local HTTP bridge, fetches the
# configuration on creation, and leaves document state to the agent.

require "json"
require "net/http"
require "uri"

class LSPClient
  attr_reader :extension_to_language

  # A client, or nil when CODECRAFTERS_LSP_URL isn't set.
  def self.from_environment
    return nil unless ENV.key?("CODECRAFTERS_LSP_URL")

    new
  end

  def initialize
    @url = ENV.fetch("CODECRAFTERS_LSP_URL") { raise "Run with the course LSP transport" }
    @extension_to_language = call("configuration", {})["extensionToLanguage"]
  end

  # Posts the payload to <url>/<action> and returns the parsed JSON reply.
  def call(action, payload)
    uri = URI("#{@url}/#{action}")
    response = Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == "https",
                                                    open_timeout: 10, read_timeout: 10) do |http|
      request = Net::HTTP::Post.new(uri, "Content-Type" => "application/json")
      request.body = JSON.generate(payload)
      http.request(request)
    end
    body = response.body.to_s.dup.force_encoding(Encoding::UTF_8)
    raise body unless response.code == "200"

    JSON.parse(body, quirks_mode: true)
  end

  def request(method, params)
    call("request", { "method" => method, "params" => params })
  end

  def notify(method, params)
    call("notify", { "method" => method, "params" => params })
  end

  def notifications(after = 0, timeout_ms = 0)
    call("notifications", { "after" => after, "timeoutMs" => timeout_ms })
  end
end
