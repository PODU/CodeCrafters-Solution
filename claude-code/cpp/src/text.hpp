#pragma once

#include <cstddef>
#include <string>
#include <string_view>
#include <vector>

/**
 * String helpers that behave like the Java String methods the rest of the code
 * relies on. Strings are UTF-8. "Whitespace" means Java's Character.isWhitespace,
 * so strip() and isBlank() treat Unicode spaces the way Java does.
 */
namespace text {

bool isWhitespace(char32_t codePoint);

/** Java's String.strip(), stripLeading() and isBlank(). */
std::string strip(std::string_view s);
std::string stripLeading(std::string_view s);
bool isBlank(std::string_view s);

/** True when the first character is whitespace, like Character.isWhitespace(s.charAt(0)). */
bool startsWithWhitespace(std::string_view s);

/** Java's String.lines(): split on \n, \r or \r\n, with no trailing empty line. */
std::vector<std::string> lines(std::string_view s);

/** Splits around runs of ASCII whitespace, like Java's split("\\s+") on a stripped string. */
std::vector<std::string> splitWhitespace(std::string_view s);

/** Java regex \s: ASCII space, \t, \n, \x0B, \f or \r. */
bool isRegexSpace(char c);

std::string replaceAll(std::string s, std::string_view from, std::string_view to);
std::string toLowerAscii(std::string_view s);
bool equalsIgnoreCase(std::string_view a, std::string_view b);

/** Decodes bytes as UTF-8 the way Java's new String(bytes, UTF_8) does: bad sequences become U+FFFD. */
std::string toValidUtf8(std::string_view bytes);
bool isValidUtf8(std::string_view bytes);

/** The length Java's String.length() would report: UTF-16 code units. */
std::size_t utf16Length(std::string_view utf8);

/** The first `units` UTF-16 code units of a valid UTF-8 string, like Java's substring(0, units). */
std::string utf16Prefix(std::string_view utf8, std::size_t units);

}  // namespace text
