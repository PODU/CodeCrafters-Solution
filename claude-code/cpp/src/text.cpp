#include "text.hpp"

#include <cstdint>

namespace text {
namespace {

constexpr char32_t kInvalid = 0xFFFFFFFF;

/**
 * Decodes one well-formed UTF-8 sequence starting at s[i]. Returns the code point
 * and its byte length, or kInvalid with the length of the maximal bad subpart
 * (at least 1), which is what Java replaces with a single U+FFFD.
 */
char32_t decodeAt(std::string_view s, std::size_t i, std::size_t& length) {
    auto byte = [&](std::size_t k) { return static_cast<std::uint8_t>(s[k]); };
    std::uint8_t lead = byte(i);
    length = 1;
    if (lead < 0x80) {
        return lead;
    }
    std::size_t need;
    std::uint8_t low = 0x80, high = 0xBF;
    char32_t codePoint;
    if (lead >= 0xC2 && lead <= 0xDF) {
        need = 1;
        codePoint = lead & 0x1F;
    } else if (lead >= 0xE0 && lead <= 0xEF) {
        need = 2;
        codePoint = lead & 0x0F;
        if (lead == 0xE0) low = 0xA0;
        if (lead == 0xED) high = 0x9F;  // no surrogates
    } else if (lead >= 0xF0 && lead <= 0xF4) {
        need = 3;
        codePoint = lead & 0x07;
        if (lead == 0xF0) low = 0x90;
        if (lead == 0xF4) high = 0x8F;
    } else {
        return kInvalid;
    }
    std::size_t j = i + 1;
    for (std::size_t k = 0; k < need; k++, j++) {
        std::uint8_t lo = k == 0 ? low : 0x80;
        std::uint8_t hi = k == 0 ? high : 0xBF;
        if (j >= s.size() || byte(j) < lo || byte(j) > hi) {
            length = j - i;
            return kInvalid;
        }
        codePoint = (codePoint << 6) | (byte(j) & 0x3F);
    }
    length = j - i;
    return codePoint;
}

std::size_t leadingWhitespace(std::string_view s) {
    std::size_t i = 0;
    while (i < s.size()) {
        std::size_t length;
        char32_t cp = decodeAt(s, i, length);
        if (cp == kInvalid || !isWhitespace(cp)) {
            break;
        }
        i += length;
    }
    return i;
}

std::size_t trailingWhitespace(std::string_view s) {
    std::size_t end = s.size();
    while (end > 0) {
        // Step back to the start of the last character.
        std::size_t start = end - 1;
        while (start > 0 && end - start < 4 && (static_cast<std::uint8_t>(s[start]) & 0xC0) == 0x80) {
            start--;
        }
        std::size_t length;
        char32_t cp = decodeAt(s, start, length);
        if (cp == kInvalid || start + length != end || !isWhitespace(cp)) {
            break;
        }
        end = start;
    }
    return s.size() - end;
}

}  // namespace

bool isWhitespace(char32_t cp) {
    return (cp >= 0x09 && cp <= 0x0D) || (cp >= 0x1C && cp <= 0x20) || cp == 0x1680 ||
           (cp >= 0x2000 && cp <= 0x2006) || (cp >= 0x2008 && cp <= 0x200A) || cp == 0x2028 ||
           cp == 0x2029 || cp == 0x205F || cp == 0x3000;
}

std::string strip(std::string_view s) {
    std::size_t lead = leadingWhitespace(s);
    if (lead == s.size()) {
        return "";
    }
    return std::string(s.substr(lead, s.size() - lead - trailingWhitespace(s)));
}

std::string stripLeading(std::string_view s) {
    return std::string(s.substr(leadingWhitespace(s)));
}

bool isBlank(std::string_view s) {
    return leadingWhitespace(s) == s.size();
}

bool startsWithWhitespace(std::string_view s) {
    if (s.empty()) {
        return false;
    }
    std::size_t length;
    char32_t cp = decodeAt(s, 0, length);
    return cp != kInvalid && isWhitespace(cp);
}

std::vector<std::string> lines(std::string_view s) {
    std::vector<std::string> result;
    std::size_t start = 0;
    std::size_t i = 0;
    while (i < s.size()) {
        if (s[i] == '\n' || s[i] == '\r') {
            result.emplace_back(s.substr(start, i - start));
            if (s[i] == '\r' && i + 1 < s.size() && s[i + 1] == '\n') {
                i++;
            }
            start = ++i;
        } else {
            i++;
        }
    }
    if (start < s.size()) {
        result.emplace_back(s.substr(start));
    }
    return result;
}

bool isRegexSpace(char c) {
    return c == ' ' || c == '\t' || c == '\n' || c == '\x0B' || c == '\f' || c == '\r';
}

std::vector<std::string> splitWhitespace(std::string_view s) {
    std::vector<std::string> words;
    std::size_t i = 0;
    while (i < s.size()) {
        while (i < s.size() && isRegexSpace(s[i])) i++;
        std::size_t start = i;
        while (i < s.size() && !isRegexSpace(s[i])) i++;
        if (i > start) {
            words.emplace_back(s.substr(start, i - start));
        }
    }
    return words;
}

std::string replaceAll(std::string s, std::string_view from, std::string_view to) {
    if (from.empty()) {
        return s;
    }
    std::size_t at = 0;
    while ((at = s.find(from, at)) != std::string::npos) {
        s.replace(at, from.size(), to);
        at += to.size();
    }
    return s;
}

std::string toLowerAscii(std::string_view s) {
    std::string lower(s);
    for (char& c : lower) {
        if (c >= 'A' && c <= 'Z') c = static_cast<char>(c - 'A' + 'a');
    }
    return lower;
}

bool equalsIgnoreCase(std::string_view a, std::string_view b) {
    return a.size() == b.size() && toLowerAscii(a) == toLowerAscii(b);
}

std::string toValidUtf8(std::string_view bytes) {
    std::string out;
    out.reserve(bytes.size());
    std::size_t i = 0;
    while (i < bytes.size()) {
        std::size_t length;
        char32_t cp = decodeAt(bytes, i, length);
        if (cp == kInvalid) {
            out += "\xEF\xBF\xBD";  // U+FFFD
        } else {
            out.append(bytes.substr(i, length));
        }
        i += length;
    }
    return out;
}

bool isValidUtf8(std::string_view bytes) {
    std::size_t i = 0;
    while (i < bytes.size()) {
        std::size_t length;
        if (decodeAt(bytes, i, length) == kInvalid) {
            return false;
        }
        i += length;
    }
    return true;
}

std::size_t utf16Length(std::string_view utf8) {
    std::size_t units = 0;
    for (char c : utf8) {
        auto byte = static_cast<std::uint8_t>(c);
        if ((byte & 0xC0) != 0x80) {
            units += byte >= 0xF0 ? 2 : 1;  // four-byte sequences are surrogate pairs
        }
    }
    return units;
}

std::string utf16Prefix(std::string_view utf8, std::size_t units) {
    std::size_t counted = 0;
    std::size_t i = 0;
    while (i < utf8.size()) {
        std::size_t length;
        char32_t cp = decodeAt(utf8, i, length);
        std::size_t width = (cp != kInvalid && cp >= 0x10000) ? 2 : 1;
        if (counted + width > units) {
            // Java could cut a surrogate pair in half here; the whole character is left out
            // instead, so the text stays valid.
            break;
        }
        counted += width;
        i += length;
    }
    return std::string(utf8.substr(0, i));
}

}  // namespace text
