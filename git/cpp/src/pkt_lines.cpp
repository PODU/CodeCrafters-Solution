#include "pkt_lines.hpp"

#include <cstdio>
#include <stdexcept>

namespace git {

std::optional<std::string_view> PktLines::next() {
    std::size_t length = 0;
    for (char c : data_.substr(position_, 4)) {
        int digit;
        if (c >= '0' && c <= '9') {
            digit = c - '0';
        } else if (c >= 'a' && c <= 'f') {
            digit = c - 'a' + 10;
        } else if (c >= 'A' && c <= 'F') {
            digit = c - 'A' + 10;
        } else {
            throw std::runtime_error("malformed pkt-line at byte " + std::to_string(position_));
        }
        length = length * 16 + static_cast<std::size_t>(digit);
    }
    if (length == 0) {
        position_ += 4;
        return std::nullopt;
    }
    if (length < 4 || position_ + length > data_.size()) {
        throw std::runtime_error("malformed pkt-line at byte " + std::to_string(position_));
    }
    std::string_view line = data_.substr(position_ + 4, length - 4);
    position_ += length;
    return line;
}

void PktLines::write(std::string& out, std::string_view line) {
    char length[5];
    std::snprintf(length, sizeof length, "%04zx", line.size() + 4);
    out += length;
    out += line;
}

}  // namespace git
