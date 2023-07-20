#pragma once

#include <cstddef>
#include <string>
#include <vector>

// A line of text as Unicode code points, plus where each code point starts in
// the original bytes so matches can be printed straight from them.
struct DecodedText {
    std::u32string text;
    std::vector<std::size_t> offsets; // one per code point, then the byte length at the end
};

// A byte that isn't valid UTF-8 becomes a code point of its own above U+10FFFF,
// so . can still match it and it prints back unchanged.
inline DecodedText decode_utf8(const char* data, std::size_t size) {
    DecodedText decoded;
    decoded.text.reserve(size);
    decoded.offsets.reserve(size + 1);
    const auto* bytes = reinterpret_cast<const unsigned char*>(data);
    std::size_t i = 0;
    while (i < size) {
        const unsigned char lead = bytes[i];
        char32_t cp = lead;
        char32_t min = 0;
        std::size_t length = 1;
        bool valid = true;
        if (lead >= 0x80) {
            if ((lead & 0xE0) == 0xC0) {
                length = 2, cp = lead & 0x1F, min = 0x80;
            } else if ((lead & 0xF0) == 0xE0) {
                length = 3, cp = lead & 0x0F, min = 0x800;
            } else if ((lead & 0xF8) == 0xF0) {
                length = 4, cp = lead & 0x07, min = 0x10000;
            } else {
                valid = false;
            }
            valid = valid && i + length <= size;
            for (std::size_t j = 1; valid && j < length; ++j) {
                if ((bytes[i + j] & 0xC0) != 0x80) {
                    valid = false;
                } else {
                    cp = (cp << 6) | (bytes[i + j] & 0x3F);
                }
            }
            if (valid && (cp < min || cp > 0x10FFFF || (cp >= 0xD800 && cp <= 0xDFFF))) {
                valid = false;
            }
            if (!valid) {
                cp = 0x110000 + lead;
                length = 1;
            }
        }
        decoded.offsets.push_back(i);
        decoded.text.push_back(cp);
        i += length;
    }
    decoded.offsets.push_back(size);
    return decoded;
}
