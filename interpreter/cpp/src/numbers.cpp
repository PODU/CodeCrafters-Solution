#ifndef __USE_MINGW_ANSI_STDIO
#define __USE_MINGW_ANSI_STDIO 1
#endif
#include "numbers.hpp"
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <vector>

namespace numbers {
namespace {

std::string special(double value) {
    if (std::isnan(value)) return "NaN";
    return value > 0 ? "+Inf" : "-Inf";
}

// Shortest digits that read back as the same double. The first digit has decimal
// exponent `exponent`. value must be finite and nonzero.
void shortest(double value, std::string& digits, int& exponent) {
    double magnitude = std::fabs(value);
    char buffer[64];
    for (int precision = 0; precision <= 17; precision++) {
        std::snprintf(buffer, sizeof buffer, "%.*e", precision, magnitude);
        if (std::strtod(buffer, nullptr) == magnitude) break;
    }
    std::string text(buffer);
    std::string::size_type e = text.find('e');
    std::string mantissa = text.substr(0, e);
    exponent = std::atoi(text.c_str() + e + 1);
    digits.clear();
    for (std::string::size_type i = 0; i < mantissa.size(); i++) {
        if (mantissa[i] != '.') digits += mantissa[i];
    }
    while (digits.size() > 1 && digits[digits.size() - 1] == '0') digits.erase(digits.size() - 1);
}

std::string plainDigits(const std::string& digits, int exponent) {
    int count = static_cast<int>(digits.size());
    if (exponent >= count - 1) {
        return digits + std::string(exponent - count + 1, '0');
    }
    if (exponent >= 0) {
        return digits.substr(0, exponent + 1) + "." + digits.substr(exponent + 1);
    }
    return "0." + std::string(-exponent - 1, '0') + digits;
}

} // namespace

double parse(const std::string& text) {
    return std::strtod(text.c_str(), nullptr);
}

std::string literal(double value) {
    std::vector<char> buffer(512);
    std::snprintf(&buffer[0], buffer.size(), "%.6f", value);
    std::string text(&buffer[0]);
    if (text.find('.') == std::string::npos) return text; // inf/nan, which literals never are
    while (text[text.size() - 1] == '0') text.erase(text.size() - 1);
    if (text[text.size() - 1] == '.') text += '0';
    return text;
}

std::string plain(double value) {
    if (std::isnan(value) || std::isinf(value)) return special(value);
    if (value == 0) return std::signbit(value) ? "-0" : "0";
    std::string digits;
    int exponent;
    shortest(value, digits, exponent);
    return (value < 0 ? "-" : "") + plainDigits(digits, exponent);
}

std::string compact(double value) {
    if (std::isnan(value) || std::isinf(value) || value == 0) return plain(value);
    std::string digits;
    int exponent;
    shortest(value, digits, exponent);
    std::string sign = value < 0 ? "-" : "";
    if (exponent >= -4 && exponent < 6) return sign + plainDigits(digits, exponent);

    std::string mantissa = digits.size() == 1 ? digits : digits.substr(0, 1) + "." + digits.substr(1);
    char power[16];
    std::snprintf(power, sizeof power, "%c%02d", exponent < 0 ? '-' : '+', std::abs(exponent));
    return sign + mantissa + "e" + power;
}

} // namespace numbers
