# frozen_string_literal: true

require "json"
require_relative "lsp_client"

# Code navigation through the course's language server, using LSPClient for
# transport. This class owns the document messages: which files the server has
# open, and at which version.
class LanguageServer
  METHODS = {
    "goToDefinition" => "textDocument/definition",
    "findReferences" => "textDocument/references"
  }.freeze

  # Connects when the course transport is available (CODECRAFTERS_LSP_URL is set), otherwise nil.
  def self.connect_if_available
    client = LSPClient.from_environment
    client && new(client)
  end

  def initialize(client)
    @client = client
    # ".py" -> "python", from the server's configuration (fetched by the client).
    @extension_to_language = client.extension_to_language || {}
    # The version last sent for each open document, keyed by URI.
    @open_documents = {}
  end

  # Runs a definition or references lookup. line and character are one-based,
  # as the tool advertises them; the protocol counts from zero. The server's
  # answer is returned as it came, so the model sees the real URIs and ranges.
  def navigate(operation, file, line, character)
    method = METHODS.fetch(operation) { raise ArgumentError, "unknown LSP operation: #{operation}" }
    raise ArgumentError, "line and character are one-based, so both must be at least 1" if line < 1 || character < 1

    uri = ensure_open(file)
    params = { "textDocument" => { "uri" => uri }, "position" => { "line" => line - 1, "character" => character - 1 } }
    # Include the definition itself, so the model sees every place that names the symbol.
    params["context"] = { "includeDeclaration" => true } if method == "textDocument/references"
    JSON.generate(@client.request(method, params), quirks_mode: true)
  end

  # Tells the server a file changed on disk after a Write, so later lookups see
  # the new code. Open documents get didChange with the next version; others are
  # opened now with their new contents. Files the server doesn't handle are skipped.
  def file_written(file, contents)
    language = language_of(file)
    return if language.nil?

    uri = LanguageServer.file_uri(file)
    version = @open_documents[uri]
    return open_document(uri, language, contents) if version.nil?

    # Full synchronization: the whole new text, with no range.
    @client.notify("textDocument/didChange", {
                     "textDocument" => { "uri" => uri, "version" => version + 1 },
                     "contentChanges" => [{ "text" => contents }]
                   })
    @open_documents[uri] = version + 1
  end

  # An absolute file URI with special characters percent-encoded.
  def self.file_uri(file)
    path = file.tr("\\", "/")
    path = "/#{path}" unless path.start_with?("/") # Windows: C:/x becomes /C:/x
    encoded = path.b.gsub(%r{[^A-Za-z0-9\-._~!$&'()*+,;=:@/]}n) { |byte| format("%%%02X", byte.ord) }
    "file://#{encoded}"
  end

  private

  # Sends didOpen with the file's current contents unless the server already has it. Returns its URI.
  def ensure_open(file)
    uri = LanguageServer.file_uri(file)
    unless @open_documents.key?(uri)
      language = language_of(file)
      raise ArgumentError, "the language server doesn't handle #{File.basename(file)}" if language.nil?

      open_document(uri, language, File.binread(file).force_encoding(Encoding::UTF_8).scrub)
    end
    uri
  end

  def open_document(uri, language, text)
    @client.notify("textDocument/didOpen", {
                     "textDocument" => { "uri" => uri, "languageId" => language, "version" => 1, "text" => text }
                   })
    @open_documents[uri] = 1 # only once the server has really received it
  end

  def language_of(file)
    name = File.basename(file)
    dot = name.rindex(".")
    dot.nil? ? nil : @extension_to_language[name[dot..]]
  end
end
