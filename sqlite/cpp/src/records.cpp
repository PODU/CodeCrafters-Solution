#include "records.hpp"

#include "cursor.hpp"

#include <algorithm>
#include <bit>
#include <stdexcept>
#include <string>

namespace {

void append_utf8(std::string& out, char32_t c) {
    if (c < 0x80) {
        out += static_cast<char>(c);
    } else if (c < 0x800) {
        out += static_cast<char>(0xC0 | c >> 6);
        out += static_cast<char>(0x80 | (c & 0x3F));
    } else if (c < 0x10000) {
        out += static_cast<char>(0xE0 | c >> 12);
        out += static_cast<char>(0x80 | (c >> 6 & 0x3F));
        out += static_cast<char>(0x80 | (c & 0x3F));
    } else {
        out += static_cast<char>(0xF0 | c >> 18);
        out += static_cast<char>(0x80 | (c >> 12 & 0x3F));
        out += static_cast<char>(0x80 | (c >> 6 & 0x3F));
        out += static_cast<char>(0x80 | (c & 0x3F));
    }
}

/** UTF-16 to UTF-8. A surrogate without its other half becomes U+FFFD, as does an odd last byte. */
std::string from_utf16(std::span<const std::uint8_t> bytes, bool little_endian) {
    auto unit = [&](std::size_t i) -> char32_t {
        return little_endian ? bytes[i] | bytes[i + 1] << 8 : bytes[i] << 8 | bytes[i + 1];
    };
    std::string out;
    std::size_t i = 0;
    while (i + 1 < bytes.size()) {
        char32_t c = unit(i);
        i += 2;
        if (c >= 0xD800 && c < 0xDC00 && i + 1 < bytes.size() && unit(i) >= 0xDC00 && unit(i) < 0xE000) {
            c = 0x10000 + ((c - 0xD800) << 10) + (unit(i) - 0xDC00);
            i += 2;
        } else if (c >= 0xD800 && c < 0xE000) {
            c = 0xFFFD;
        }
        append_utf8(out, c);
    }
    if (i < bytes.size()) {
        append_utf8(out, 0xFFFD);
    }
    return out;
}

Value read_value(Cursor& body, std::int64_t serial_type, TextEncoding encoding) {
    switch (std::min<std::int64_t>(serial_type, 12)) {
    case 0:
        return std::monostate{};
    case 1:
        return body.signed_int(1);
    case 2:
        return body.signed_int(2);
    case 3:
        return body.signed_int(3);
    case 4:
        return body.signed_int(4);
    case 5:
        return body.signed_int(6);
    case 6:
        return body.signed_int(8);
    case 7:
        return std::bit_cast<double>(body.signed_int(8));
    case 8:
        return std::int64_t{0}; // the constants 0 and 1 take no space in the body at all
    case 9:
        return std::int64_t{1};
    case 10:
    case 11:
        throw std::runtime_error("reserved serial type " + std::to_string(serial_type));
    default: {
        // From 12 up: even numbers are blobs, odd numbers are text.
        if (serial_type % 2 == 0) {
            auto blob = body.take(static_cast<std::size_t>((serial_type - 12) / 2));
            return std::vector<std::uint8_t>(blob.begin(), blob.end());
        }
        auto text = body.take(static_cast<std::size_t>((serial_type - 13) / 2));
        if (encoding == TextEncoding::utf8) {
            return std::string(text.begin(), text.end());
        }
        return from_utf16(text, encoding == TextEncoding::utf16le);
    }
    }
}

} // namespace

namespace records {

std::vector<Value> decode(std::span<const std::uint8_t> payload, TextEncoding encoding) {
    Cursor header(payload, 0);
    auto header_size = static_cast<std::size_t>(header.varint()); // this count includes the varint itself
    std::vector<std::int64_t> serial_types;
    while (header.position() < header_size) {
        serial_types.push_back(header.varint());
    }

    Cursor body(payload, header_size);
    std::vector<Value> values;
    values.reserve(serial_types.size());
    for (std::int64_t serial_type : serial_types) {
        values.push_back(read_value(body, serial_type, encoding));
    }
    return values;
}

} // namespace records
