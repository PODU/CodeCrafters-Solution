#include "tracker.hpp"

#include <algorithm>
#include <cctype>
#include <cstdio>
#include <stdexcept>

#include "bencode.hpp"
#include "peer_connection.hpp"

namespace {

constexpr int kConnectTimeoutMs = 10'000;
constexpr int kReadTimeoutMs = 20'000;
constexpr int kMaxRedirects = 5;

struct Url {
    std::string host;
    uint16_t port = 80;
    std::string target;  // path and query
};

// Trackers are plain HTTP, so http://host[:port][/path][?query] is all we need to understand.
Url parse_url(const std::string& text) {
    const std::string scheme = "http://";
    if (text.size() < scheme.size() ||
        !std::equal(scheme.begin(), scheme.end(), text.begin(),
                    [](char a, char b) { return a == std::tolower(static_cast<unsigned char>(b)); })) {
        throw std::invalid_argument("only http:// trackers are supported: " + text);
    }
    std::string rest = text.substr(scheme.size());
    std::size_t slash = rest.find_first_of("/?");
    std::string authority = rest.substr(0, slash);
    Url url;
    url.target = slash == std::string::npos ? "/" : rest.substr(slash);
    if (url.target[0] == '?') url.target = "/" + url.target;

    std::size_t colon = authority.rfind(':');
    if (colon != std::string::npos && authority.find(']', colon) == std::string::npos) {
        url.host = authority.substr(0, colon);
        url.port = static_cast<uint16_t>(std::stoi(authority.substr(colon + 1)));
    } else {
        url.host = authority;
    }
    if (url.host.size() > 2 && url.host.front() == '[' && url.host.back() == ']') {
        url.host = url.host.substr(1, url.host.size() - 2);
    }
    if (url.host.empty()) {
        throw std::invalid_argument("tracker URL has no host: " + text);
    }
    return url;
}

std::string lowercase(std::string text) {
    std::transform(text.begin(), text.end(), text.begin(),
                   [](unsigned char c) { return static_cast<char>(std::tolower(c)); });
    return text;
}

std::string decode_chunked(const std::string& body) {
    std::string decoded;
    std::size_t position = 0;
    while (true) {
        std::size_t line_end = body.find("\r\n", position);
        if (line_end == std::string::npos) throw std::runtime_error("bad chunked response from tracker");
        std::size_t size = std::stoul(body.substr(position, line_end - position), nullptr, 16);
        position = line_end + 2;
        if (size == 0) return decoded;
        if (position + size > body.size()) throw std::runtime_error("truncated response from tracker");
        decoded += body.substr(position, size);
        position += size + 2;
    }
}

struct Response {
    int status = 0;
    std::string location;
    std::string body;
};

Response http_get(const Url& url) {
    TcpSocket socket = TcpSocket::connect({url.host, url.port}, kConnectTimeoutMs);
    socket.set_read_timeout(kReadTimeoutMs);
    std::string host_header = url.host.find(':') != std::string::npos ? "[" + url.host + "]" : url.host;
    if (url.port != 80) host_header += ":" + std::to_string(url.port);
    socket.write_all("GET " + url.target + " HTTP/1.1\r\n" +
                     "Host: " + host_header + "\r\n" +
                     "User-Agent: codecrafters-bittorrent-cpp\r\n" +
                     "Connection: close\r\n\r\n");
    std::string raw = socket.read_to_end();

    std::size_t header_end = raw.find("\r\n\r\n");
    if (header_end == std::string::npos) {
        throw std::runtime_error("tracker sent a malformed HTTP response");
    }
    Response response;
    std::string headers = raw.substr(0, header_end);
    std::size_t first_space = headers.find(' ');
    if (first_space == std::string::npos) throw std::runtime_error("tracker sent a malformed HTTP status line");
    response.status = std::atoi(headers.c_str() + first_space + 1);

    bool chunked = false;
    long long content_length = -1;
    std::size_t line_start = headers.find("\r\n");
    while (line_start != std::string::npos) {
        line_start += 2;
        std::size_t line_end = headers.find("\r\n", line_start);
        std::string line = headers.substr(line_start, line_end == std::string::npos ? std::string::npos : line_end - line_start);
        line_start = line_end;
        std::size_t colon = line.find(':');
        if (colon == std::string::npos) continue;
        std::string name = lowercase(line.substr(0, colon));
        std::string value = line.substr(colon + 1);
        value.erase(0, value.find_first_not_of(" \t"));
        value.erase(value.find_last_not_of(" \t") + 1);
        if (name == "transfer-encoding" && lowercase(value).find("chunked") != std::string::npos) chunked = true;
        if (name == "content-length") content_length = std::atoll(value.c_str());
        if (name == "location") response.location = value;
    }

    response.body = raw.substr(header_end + 4);
    if (chunked) {
        response.body = decode_chunked(response.body);
    } else if (content_length >= 0 && static_cast<std::size_t>(content_length) < response.body.size()) {
        response.body.resize(static_cast<std::size_t>(content_length));
    }
    return response;
}

// URL-encodes raw bytes. The info hash is binary, so every byte that isn't unreserved gets a %XX.
std::string percent_encode(const std::string& bytes) {
    std::string encoded;
    for (unsigned char c : bytes) {
        bool unreserved = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') ||
                          c == '-' || c == '_' || c == '.' || c == '~';
        if (unreserved) {
            encoded += static_cast<char>(c);
        } else {
            char escape[4];
            std::snprintf(escape, sizeof(escape), "%%%02X", c);
            encoded += escape;
        }
    }
    return encoded;
}

// Compact format: 6 bytes per peer, a 4-byte IPv4 address then a 2-byte big-endian port.
std::vector<Endpoint> decode_compact_peers(const std::string& compact) {
    std::vector<Endpoint> peers;
    for (std::size_t i = 0; i + 6 <= compact.size(); i += 6) {
        auto byte = [&](std::size_t at) { return static_cast<unsigned char>(compact[at]); };
        std::string ip = std::to_string(byte(i)) + "." + std::to_string(byte(i + 1)) + "." +
                         std::to_string(byte(i + 2)) + "." + std::to_string(byte(i + 3));
        uint16_t port = static_cast<uint16_t>((byte(i + 4) << 8) | byte(i + 5));
        peers.push_back({ip, port});
    }
    return peers;
}

}  // namespace

namespace tracker {

std::vector<Endpoint> peers(const std::string& tracker_url, const std::string& info_hash, int64_t bytes_left) {
    std::string query = "info_hash=" + percent_encode(info_hash) +
                        "&peer_id=" + our_peer_id() +
                        "&port=6881&uploaded=0&downloaded=0" +
                        "&left=" + std::to_string(bytes_left) +
                        "&compact=1";
    Url url = parse_url(tracker_url + (tracker_url.find('?') != std::string::npos ? "&" : "?") + query);

    Response response = http_get(url);
    for (int redirects = 0; response.status >= 300 && response.status < 400 && !response.location.empty();
         redirects++) {
        if (redirects == kMaxRedirects) throw std::runtime_error("tracker redirected too many times");
        if (response.location[0] == '/') {
            url.target = response.location;
        } else {
            url = parse_url(response.location);
        }
        response = http_get(url);
    }
    if (response.status != 200) {
        throw std::runtime_error("tracker answered with HTTP " + std::to_string(response.status));
    }

    Value answer = bencode::decode(response.body);
    if (const Value* reason = answer.find("failure reason"); reason != nullptr && reason->is_string()) {
        throw std::runtime_error("tracker refused: " + reason->as_string());
    }
    const Value* peers = answer.find("peers");
    if (peers == nullptr) {
        throw std::runtime_error("tracker's answer has no peers");
    }
    return decode_compact_peers(peers->as_string());
}

}  // namespace tracker
