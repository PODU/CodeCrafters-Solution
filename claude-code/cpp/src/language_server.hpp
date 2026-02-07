#pragma once

#include <filesystem>
#include <map>
#include <memory>
#include <optional>
#include <string>

#include <nlohmann/json.hpp>

#include "lsp_client.hpp"

/**
 * Code navigation through the course's language server, using the supplied
 * LSPClient for transport. This class owns the document messages: which files
 * the server has open, and at which version.
 */
class LanguageServer {
public:
    /** Connects when the course transport is available (CODECRAFTERS_LSP_URL is set), otherwise returns nullptr. */
    static std::unique_ptr<LanguageServer> connectIfAvailable();

    /**
     * Runs a definition or references lookup. line and character are one-based,
     * as the tool advertises them; the protocol counts from zero. The server's
     * answer is returned as it came, so the model sees the real URIs and ranges.
     */
    std::string navigate(const std::string& operation, const std::filesystem::path& file, int line, int character);

    /**
     * Tells the server a file changed on disk after a Write, so later lookups see
     * the new code. Open documents get didChange with the next version; others are
     * opened now with their new contents. Files the server doesn't handle are skipped.
     */
    void fileWritten(const std::filesystem::path& file, const std::string& contents);

    /** The file:// URI for a path, encoded the way Java's Path.toUri() does it. */
    static std::string toUri(const std::filesystem::path& file);

private:
    LanguageServer(std::unique_ptr<LSPClient> client, const nlohmann::json& configuration);

    /** Sends didOpen with the file's current contents unless the server already has it. Returns its URI. */
    std::string ensureOpen(const std::filesystem::path& file);
    void open(const std::string& uri, const std::string& language, const std::string& text);
    std::optional<std::string> languageOf(const std::filesystem::path& file) const;
    static nlohmann::json message(const std::string& method, nlohmann::json params);

    std::unique_ptr<LSPClient> client_;
    /** ".py" -> "python", from the server's configuration. */
    std::map<std::string, std::string> extensionToLanguage_;
    /** The version last sent for each open document, keyed by URI. */
    std::map<std::string, int> openDocuments_;
};
