#include "magnet.hpp"

#include <stdexcept>

namespace {

const std::string kPrefix = "magnet:?";
const std::string kHashPrefix = "urn:btih:";

int hex_digit(char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}

// Like Java's URLDecoder: %XX becomes that byte, and + becomes a space.
std::string url_decode(const std::string& text) {
    std::string decoded;
    for (std::size_t i = 0; i < text.size(); i++) {
        if (text[i] == '+') {
            decoded += ' ';
        } else if (text[i] == '%') {
            int high = i + 2 < text.size() ? hex_digit(text[i + 1]) : -1;
            int low = i + 2 < text.size() ? hex_digit(text[i + 2]) : -1;
            if (high < 0 || low < 0) {
                throw std::invalid_argument("bad % escape in magnet link");
            }
            decoded += static_cast<char>(high * 16 + low);
            i += 2;
        } else {
            decoded += text[i];
        }
    }
    return decoded;
}

std::string parse_hex(const std::string& hex) {
    if (hex.size() % 2 != 0) {
        throw std::invalid_argument("info hash has an odd number of hex digits");
    }
    std::string bytes;
    for (std::size_t i = 0; i < hex.size(); i += 2) {
        int high = hex_digit(hex[i]);
        int low = hex_digit(hex[i + 1]);
        if (high < 0 || low < 0) {
            throw std::invalid_argument("info hash isn't hex: " + hex);
        }
        bytes += static_cast<char>(high * 16 + low);
    }
    return bytes;
}

}  // namespace

Magnet Magnet::parse(const std::string& link) {
    if (link.rfind(kPrefix, 0) != 0) {
        throw std::invalid_argument("not a magnet link: " + link);
    }
    std::optional<std::string> info_hash;
    Magnet magnet;

    std::string query = link.substr(kPrefix.size());
    std::size_t start = 0;
    while (start <= query.size()) {
        std::size_t amp = query.find('&', start);
        if (amp == std::string::npos) amp = query.size();
        std::string parameter = query.substr(start, amp - start);
        start = amp + 1;

        std::size_t equals = parameter.find('=');
        if (equals == std::string::npos) {
            continue;
        }
        std::string key = parameter.substr(0, equals);
        std::string value = url_decode(parameter.substr(equals + 1));
        if (key == "xt") {
            if (value.rfind(kHashPrefix, 0) == 0) {
                info_hash = parse_hex(value.substr(kHashPrefix.size()));
            }
        } else if (key == "dn") {
            magnet.name = value;
        } else if (key == "tr" && !magnet.tracker_url) {
            magnet.tracker_url = value;  // we only use the first tracker
        }
    }
    if (!info_hash) {
        throw std::invalid_argument("magnet link has no xt=urn:btih: info hash");
    }
    magnet.info_hash = *info_hash;
    return magnet;
}
