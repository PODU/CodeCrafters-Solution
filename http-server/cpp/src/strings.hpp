#pragma once

#include <cctype>
#include <string>
#include <string_view>
#include <vector>

/** Small string helpers shared by the request parser and the routes. */
namespace strings {

inline std::string_view strip(std::string_view text) {
    constexpr std::string_view whitespace = " \t\n\v\f\r";
    auto first = text.find_first_not_of(whitespace);
    if (first == std::string_view::npos) {
        return {};
    }
    return text.substr(first, text.find_last_not_of(whitespace) - first + 1);
}

/** Lower-cases ASCII letters. Header names and tokens are ASCII, so that's all we need. */
inline std::string to_lower(std::string_view text) {
    std::string lowered(text);
    for (char& c : lowered) {
        c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
    }
    return lowered;
}

/** Splits on every separator, keeping empty pieces. Always returns at least one piece. */
inline std::vector<std::string_view> split(std::string_view text, char separator) {
    std::vector<std::string_view> pieces;
    while (true) {
        auto at = text.find(separator);
        pieces.push_back(text.substr(0, at));
        if (at == std::string_view::npos) {
            return pieces;
        }
        text.remove_prefix(at + 1);
    }
}

} // namespace strings
