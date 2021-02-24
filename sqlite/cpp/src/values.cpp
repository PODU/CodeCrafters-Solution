#include "values.hpp"

#include <bit>
#include <charconv>
#include <cmath>
#include <stdexcept>
#include <system_error>

namespace {

int sort_class(const Value& value) {
    if (std::holds_alternative<std::monostate>(value)) {
        return 0;
    }
    if (std::holds_alternative<std::int64_t>(value) || std::holds_alternative<double>(value)) {
        return 1;
    }
    return std::holds_alternative<std::string>(value) ? 2 : 3;
}

double as_double(const Value& number) {
    if (const auto* whole = std::get_if<std::int64_t>(&number)) {
        return static_cast<double>(*whole);
    }
    return std::get<double>(number);
}

/** Orders -0.0 before 0.0, and NaN after everything, as Java's Double.compare does. */
int compare_doubles(double a, double b) {
    if (a < b) {
        return -1;
    }
    if (a > b) {
        return 1;
    }
    auto bits = [](double d) {
        return std::isnan(d) ? std::int64_t{0x7ff8000000000000} : std::bit_cast<std::int64_t>(d);
    };
    return bits(a) == bits(b) ? 0 : (bits(a) < bits(b) ? -1 : 1);
}

template <typename T>
int three_way(const T& a, const T& b) {
    return a < b ? -1 : (b < a ? 1 : 0);
}

std::string_view strip(std::string_view text) {
    constexpr std::string_view whitespace = " \t\n\v\f\r";
    auto start = text.find_first_not_of(whitespace);
    if (start == std::string_view::npos) {
        return {};
    }
    return text.substr(start, text.find_last_not_of(whitespace) - start + 1);
}

std::optional<Value> as_number(std::string_view text) {
    text = strip(text);
    if (auto whole = values::parse_integer(text)) {
        return Value{*whole};
    }
    if (auto real = values::parse_real(text)) {
        return Value{*real};
    }
    return std::nullopt;
}

/**
 * Prints a real the way the Java version does. Whole numbers keep a ".0", as
 * in SQLite. Otherwise, it's the fewest digits that still give back the same
 * double, laid out like Java's BigDecimal.valueOf(d).toString(): plain
 * decimals, unless the number is huge, or smaller than 0.000001.
 */
std::string format_real(double d) {
    if (std::isinf(d)) {
        return d > 0 ? "Inf" : "-Inf";
    }
    if (std::isnan(d)) {
        throw std::invalid_argument("Infinite or NaN");
    }
    if (d == std::rint(d) && std::abs(d) < 1e15) {
        return std::to_string(static_cast<std::int64_t>(d)) + ".0";
    }

    // The shortest digits that round-trip, as in "1.2345e+07".
    char buffer[64];
    char* end = std::to_chars(buffer, buffer + sizeof buffer, std::abs(d), std::chars_format::scientific).ptr;
    std::string_view shortest(buffer, end);
    auto e = shortest.find('e');
    std::string digits(shortest.substr(0, e));
    std::erase(digits, '.');
    int exponent = 0;
    std::from_chars(shortest.data() + e + 1 + (shortest[e + 1] == '+'), end, exponent);

    // Java writes numbers outside [0.001, 10^7) as "1.0E20", with at least one
    // digit after the point, and BigDecimal keeps that digit.
    bool plain = std::abs(d) >= 1e-3 && std::abs(d) < 1e7;
    if (!plain && digits.size() == 1) {
        digits += '0';
    }
    int length = static_cast<int>(digits.size());
    int scale = length - 1 - exponent; // how many digits come after the point

    std::string text = d < 0 ? "-" : "";
    if (scale >= 0 && exponent >= -6) {
        if (scale >= length) {
            text += "0." + std::string(scale - length, '0') + digits;
        } else {
            text += digits.substr(0, length - scale) + "." + digits.substr(length - scale);
        }
        return text;
    }
    text += digits.substr(0, 1) + "." + digits.substr(1) + "E" + (exponent > 0 ? "+" : "") + std::to_string(exponent);
    return text;
}

} // namespace

namespace values {

int compare(const Value& a, const Value& b) {
    int class_a = sort_class(a);
    int class_b = sort_class(b);
    if (class_a != class_b) {
        return class_a < class_b ? -1 : 1;
    }
    switch (class_a) {
    case 0:
        return 0;
    case 1:
        if (std::holds_alternative<std::int64_t>(a) && std::holds_alternative<std::int64_t>(b)) {
            return three_way(std::get<std::int64_t>(a), std::get<std::int64_t>(b));
        }
        return compare_doubles(as_double(a), as_double(b));
    case 2: {
        // std::string compares its chars as unsigned, so this is byte order.
        int comparison = std::get<std::string>(a).compare(std::get<std::string>(b));
        return comparison < 0 ? -1 : (comparison > 0 ? 1 : 0);
    }
    default:
        return three_way(std::get<std::vector<std::uint8_t>>(a), std::get<std::vector<std::uint8_t>>(b));
    }
}

int compare_loosely(const Value& a, const Value& b) {
    if (sort_class(a) == 1 && std::holds_alternative<std::string>(b)) {
        auto number = as_number(std::get<std::string>(b));
        return compare(a, number ? *number : b);
    }
    if (std::holds_alternative<std::string>(a) && sort_class(b) == 1) {
        auto number = as_number(std::get<std::string>(a));
        return compare(number ? *number : a, b);
    }
    return compare(a, b);
}

std::string format(const Value& value) {
    if (const auto* whole = std::get_if<std::int64_t>(&value)) {
        return std::to_string(*whole);
    }
    if (const auto* real = std::get_if<double>(&value)) {
        return format_real(*real);
    }
    if (const auto* text = std::get_if<std::string>(&value)) {
        return *text;
    }
    if (const auto* blob = std::get_if<std::vector<std::uint8_t>>(&value)) {
        return {blob->begin(), blob->end()};
    }
    return "";
}

std::optional<std::int64_t> parse_integer(std::string_view text) {
    if (text.starts_with('+')) {
        text.remove_prefix(1); // from_chars only takes a -
        if (text.starts_with('-')) {
            return std::nullopt;
        }
    }
    std::int64_t value = 0;
    const char* end = text.data() + text.size();
    auto [stopped, error] = std::from_chars(text.data(), end, value);
    if (text.empty() || error != std::errc{} || stopped != end) {
        return std::nullopt;
    }
    return value;
}

std::optional<double> parse_real(std::string_view text) {
    if (text.starts_with('+')) {
        text.remove_prefix(1);
        if (text.starts_with('-')) {
            return std::nullopt;
        }
    }
    double value = 0;
    const char* end = text.data() + text.size();
    auto [stopped, error] = std::from_chars(text.data(), end, value);
    if (text.empty() || error != std::errc{} || stopped != end) {
        return std::nullopt;
    }
    return value;
}

} // namespace values
