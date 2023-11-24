#include "request.hpp"

#include "socket.hpp"
#include "strings.hpp"

#include <charconv>
#include <utility>

namespace {

constexpr std::size_t max_line = 8 * 1024;
constexpr std::size_t max_headers = 100;

using Headers = std::unordered_map<std::string, std::string>;

/**
 * Reads one line, without its line ending. Lines should end in CRLF, but a bare
 * LF is accepted too. Returns nullopt at the end of the stream if nothing was read.
 */
std::optional<std::string> read_line(Socket& in) {
    std::string line;
    while (true) {
        auto b = in.read_byte();
        if (!b) {
            if (line.empty()) {
                return std::nullopt;
            }
            throw BadRequest(400, "connection closed in the middle of a line");
        }
        if (*b == '\n') {
            break;
        }
        line.push_back(static_cast<char>(*b));
        if (line.size() > max_line) {
            throw BadRequest(431, "line too long");
        }
    }
    if (!line.empty() && line.back() == '\r') {
        line.pop_back();
    }
    return line;
}

/** Parses the whole of text as an integer. An optional leading + or - is allowed. */
template <typename T>
std::optional<T> parse_integer(std::string_view text, int base) {
    if (text.starts_with('+')) {
        text.remove_prefix(1);
        if (text.starts_with('-')) {
            return std::nullopt;
        }
    }
    T value{};
    const char* end = text.data() + text.size();
    auto [stopped, error] = std::from_chars(text.data(), end, value, base);
    if (error != std::errc{} || stopped != end) {
        return std::nullopt;
    }
    return value;
}

/** Chunked bodies are a series of "<size in hex>\r\n<data>\r\n", ending with a chunk of size 0. */
std::string read_chunked(Socket& in) {
    std::string body;
    while (true) {
        auto size_line = read_line(in);
        if (!size_line) {
            throw BadRequest(400, "connection closed in the middle of a chunked body");
        }
        std::string_view hex = *size_line;
        hex = strings::strip(hex.substr(0, hex.find(';'))); // chunk extensions can follow the size; they're ignored
        auto size = parse_integer<int>(hex, 16);
        if (!size) {
            throw BadRequest(400, "bad chunk size: " + *size_line);
        }
        if (*size < 0 || body.size() + static_cast<std::size_t>(*size) > Request::max_body) {
            throw BadRequest(413, "body too big");
        }
        if (*size == 0) {
            // Optional trailer headers follow the last chunk, up to a blank line.
            std::optional<std::string> trailer;
            do {
                trailer = read_line(in);
            } while (trailer && !trailer->empty());
            return body;
        }
        auto chunk = in.read_bytes(static_cast<std::size_t>(*size));
        if (chunk.size() < static_cast<std::size_t>(*size)) {
            throw BadRequest(400, "connection closed in the middle of a chunk");
        }
        body += chunk;
        read_line(in); // the CRLF after each chunk's data
    }
}

std::string read_body(Socket& in, const Headers& headers) {
    if (auto transfer_encoding = headers.find("transfer-encoding"); transfer_encoding != headers.end()) {
        if (strings::to_lower(transfer_encoding->second) != "chunked") {
            throw BadRequest(501, "unsupported transfer encoding " + transfer_encoding->second);
        }
        return read_chunked(in);
    }

    auto content_length = headers.find("content-length");
    if (content_length == headers.end()) {
        return {};
    }
    auto length = parse_integer<long long>(content_length->second, 10);
    if (!length || *length < 0) {
        throw BadRequest(400, "bad Content-Length: " + content_length->second);
    }
    if (static_cast<unsigned long long>(*length) > Request::max_body) {
        throw BadRequest(413, "body too big");
    }
    auto body = in.read_bytes(static_cast<std::size_t>(*length));
    if (body.size() < static_cast<std::size_t>(*length)) {
        throw BadRequest(400, "connection closed before the whole body arrived");
    }
    return body;
}

} // namespace

std::optional<std::string_view> Request::header(std::string_view name) const {
    auto found = headers.find(strings::to_lower(name));
    if (found == headers.end()) {
        return std::nullopt;
    }
    return found->second;
}

std::string_view Request::path() const {
    return std::string_view(target).substr(0, target.find('?'));
}

bool Request::keep_alive() const {
    auto tokens = strings::to_lower(header("Connection").value_or(""));
    if (version == "HTTP/1.0") {
        return tokens.contains("keep-alive");
    }
    return !tokens.contains("close");
}

std::optional<Request> Request::read(Socket& in) {
    auto request_line = read_line(in);
    // Some clients send stray blank lines between requests, and RFC 9112 says to skip them.
    while (request_line && request_line->empty()) {
        request_line = read_line(in);
    }
    if (!request_line) {
        return std::nullopt;
    }

    auto parts = strings::split(*request_line, ' ');
    // Trailing spaces are tolerated. Any other extra space leaves an empty part, which is rejected.
    while (!parts.empty() && parts.back().empty()) {
        parts.pop_back();
    }
    if (parts.size() != 3 || parts[0].empty() || parts[1].empty()) {
        throw BadRequest(400, "bad request line: " + *request_line);
    }
    if (parts[2] != "HTTP/1.1" && parts[2] != "HTTP/1.0") {
        throw BadRequest(505, "unsupported version " + std::string(parts[2]));
    }

    Request request{.method = std::string(parts[0]), .target = std::string(parts[1]), .version = std::string(parts[2])};
    while (true) {
        auto line = read_line(in);
        if (!line) {
            throw BadRequest(400, "connection closed in the middle of the headers");
        }
        if (line->empty()) {
            break; // a blank line ends the headers
        }
        if (request.headers.size() >= max_headers) {
            throw BadRequest(431, "too many headers");
        }
        auto colon = line->find(':');
        if (colon == std::string::npos || colon == 0) {
            throw BadRequest(400, "bad header line: " + *line);
        }
        std::string_view view = *line;
        auto name = strings::to_lower(strings::strip(view.substr(0, colon)));
        std::string value(strings::strip(view.substr(colon + 1)));
        // A repeated header is the same as one header with the values joined by commas.
        auto [existing, inserted] = request.headers.try_emplace(std::move(name), value);
        if (!inserted) {
            existing->second += ", " + value;
        }
    }

    request.body = read_body(in, request.headers);
    return request;
}
