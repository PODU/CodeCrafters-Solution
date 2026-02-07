#include "language_server.hpp"

#include <cstdlib>
#include <stdexcept>

#include "files.hpp"
#include "json_util.hpp"

namespace fs = std::filesystem;

LanguageServer::LanguageServer(std::unique_ptr<LSPClient> client, const nlohmann::json& configuration)
    : client_(std::move(client)) {
    const nlohmann::json& mapping = jsonutil::path(configuration, "extensionToLanguage");
    if (mapping.is_object()) {
        for (auto it = mapping.begin(); it != mapping.end(); ++it) {
            extensionToLanguage_[it.key()] = jsonutil::asText(it.value());
        }
    }
}

std::unique_ptr<LanguageServer> LanguageServer::connectIfAvailable() {
    if (std::getenv("CODECRAFTERS_LSP_URL") == nullptr) {
        return nullptr;
    }
    auto client = std::make_unique<LSPClient>();
    nlohmann::json configuration = client->call("configuration", nlohmann::json::object());
    return std::unique_ptr<LanguageServer>(new LanguageServer(std::move(client), configuration));
}

std::string LanguageServer::navigate(const std::string& operation, const fs::path& file, int line, int character) {
    std::string method;
    if (operation == "goToDefinition") {
        method = "textDocument/definition";
    } else if (operation == "findReferences") {
        method = "textDocument/references";
    } else {
        throw std::invalid_argument("unknown LSP operation: " + operation);
    }
    if (line < 1 || character < 1) {
        throw std::invalid_argument("line and character are one-based, so both must be at least 1");
    }

    nlohmann::json params;
    params["textDocument"] = {{"uri", ensureOpen(file)}};
    params["position"] = {{"line", line - 1}, {"character", character - 1}};
    if (method == "textDocument/references") {
        // Include the definition itself, so the model sees every place that names the symbol.
        params["context"] = {{"includeDeclaration", true}};
    }
    return client_->call("request", message(method, params)).dump();
}

void LanguageServer::fileWritten(const fs::path& file, const std::string& contents) {
    std::optional<std::string> language = languageOf(file);
    if (!language) {
        return;
    }
    std::string uri = toUri(file);
    auto version = openDocuments_.find(uri);
    if (version == openDocuments_.end()) {
        open(uri, *language, contents);
        return;
    }
    int next = version->second + 1;
    nlohmann::json params;
    params["textDocument"] = {{"uri", uri}, {"version", next}};
    // Full synchronization: the whole new text, with no range.
    params["contentChanges"] = nlohmann::json::array({{{"text", contents}}});
    client_->call("notify", message("textDocument/didChange", params));
    openDocuments_[uri] = next;
}

std::string LanguageServer::ensureOpen(const fs::path& file) {
    std::string uri = toUri(file);
    if (!openDocuments_.contains(uri)) {
        std::optional<std::string> language = languageOf(file);
        if (!language) {
            throw std::invalid_argument("the language server doesn't handle " + file.filename().string());
        }
        open(uri, *language, files::readUtf8(file));
    }
    return uri;
}

void LanguageServer::open(const std::string& uri, const std::string& language, const std::string& text) {
    nlohmann::json params;
    params["textDocument"] = {{"uri", uri}, {"languageId", language}, {"version", 1}, {"text", text}};
    client_->call("notify", message("textDocument/didOpen", params));
    openDocuments_[uri] = 1;  // only once the server has really received it
}

std::optional<std::string> LanguageServer::languageOf(const fs::path& file) const {
    std::string name = file.filename().string();
    std::size_t dot = name.rfind('.');
    if (dot == std::string::npos) {
        return std::nullopt;
    }
    auto it = extensionToLanguage_.find(name.substr(dot));
    if (it == extensionToLanguage_.end()) {
        return std::nullopt;
    }
    return it->second;
}

nlohmann::json LanguageServer::message(const std::string& method, nlohmann::json params) {
    nlohmann::json message;
    message["method"] = method;
    message["params"] = std::move(params);
    return message;
}

std::string LanguageServer::toUri(const fs::path& file) {
    // Characters Java leaves as they are in a file URI's path; everything else is %XX encoded.
    static const std::string kAllowed =
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.!~*'()/:@&=+$,;";
    static const char* kHex = "0123456789ABCDEF";
    std::string path = file.string();
    std::error_code ignored;
    if (fs::is_directory(file, ignored) && !path.ends_with("/")) {
        path += '/';  // Java marks directories with a trailing slash
    }
    std::string uri = "file://";
    for (char c : path) {
        if (kAllowed.find(c) != std::string::npos) {
            uri += c;
        } else {
            auto byte = static_cast<unsigned char>(c);
            uri += '%';
            uri += kHex[byte >> 4];
            uri += kHex[byte & 0x0F];
        }
    }
    return uri;
}
