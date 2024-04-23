#pragma once

#include <cstdint>
#include <optional>
#include <string>
#include <string_view>
#include <vector>

// ASCII-only case changes, so binary data passes through untouched.
std::string toUpper(std::string_view text);
std::string toLower(std::string_view text);
bool equalsIgnoreCase(std::string_view a, std::string_view b);

/// Wall-clock milliseconds since the epoch, used for every expiry and deadline.
std::int64_t nowMillis();

// Two's-complement wrap-around instead of signed-overflow UB.
std::int64_t wrappingAdd(std::int64_t a, std::int64_t b);
std::int64_t wrappingMul(std::int64_t a, std::int64_t b);

/// Strict decimal integers: optional sign, digits, nothing else.
std::optional<std::int64_t> tryParseLong(std::string_view text);
std::optional<std::int32_t> tryParseInt(std::string_view text);

/// Like tryParseLong, but throws NotAnInteger.
std::int64_t parseLong(std::string_view text);
std::int32_t parseInt(std::string_view text);

/// Decimal floating point (with exponent), "Infinity" and "NaN", surrounding
/// whitespace allowed. Nullopt when it isn't a number.
std::optional<double> parseDouble(std::string_view text);

/// Integers without ".0" or exponent; anything else as the shortest digits
/// that read back as the same double, in plain notation.
std::string formatNumber(double value);

/// Fixed notation with exactly `decimals` digits, rounding half up.
std::string formatFixed(double value, int decimals);

/// Splits on runs of whitespace, dropping empty words.
std::vector<std::string> splitWords(std::string_view line);

/// Redis glob patterns: * for anything, ? for one byte, [abc] or [a-z] for a set, \ to escape.
bool globMatch(std::string_view pattern, std::string_view text);
