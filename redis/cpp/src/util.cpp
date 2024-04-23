#include "util.hpp"

#include <charconv>
#include <chrono>
#include <cmath>
#include <cstdlib>
#include <limits>
#include <system_error>
#include <utility>

#include "common.hpp"

std::string toUpper(std::string_view text) {
    std::string out(text);
    for (char& c : out) {
        if (c >= 'a' && c <= 'z') {
            c = static_cast<char>(c - 'a' + 'A');
        }
    }
    return out;
}

std::string toLower(std::string_view text) {
    std::string out(text);
    for (char& c : out) {
        if (c >= 'A' && c <= 'Z') {
            c = static_cast<char>(c - 'A' + 'a');
        }
    }
    return out;
}

bool equalsIgnoreCase(std::string_view a, std::string_view b) {
    return a.size() == b.size() && toUpper(a) == toUpper(b);
}

std::int64_t nowMillis() {
    using namespace std::chrono;
    return duration_cast<milliseconds>(system_clock::now().time_since_epoch()).count();
}

std::int64_t wrappingAdd(std::int64_t a, std::int64_t b) {
    return static_cast<std::int64_t>(static_cast<std::uint64_t>(a) + static_cast<std::uint64_t>(b));
}

std::int64_t wrappingMul(std::int64_t a, std::int64_t b) {
    return static_cast<std::int64_t>(static_cast<std::uint64_t>(a) * static_cast<std::uint64_t>(b));
}

namespace {

template <class Int>
std::optional<Int> parseInteger(std::string_view text) {
    std::string_view digits = text;
    if (!digits.empty() && digits.front() == '+') {
        digits.remove_prefix(1);
        // from_chars takes a '-' of its own, so "+-5" has to be refused here.
        if (!digits.empty() && digits.front() == '-') {
            return std::nullopt;
        }
    }
    if (digits.empty()) {
        return std::nullopt;
    }
    Int value{};
    const char* end = digits.data() + digits.size();
    auto [ptr, ec] = std::from_chars(digits.data(), end, value, 10);
    if (ec != std::errc() || ptr != end) {
        return std::nullopt;
    }
    return value;
}

bool isDigit(char c) {
    return c >= '0' && c <= '9';
}

}  // namespace

std::optional<std::int64_t> tryParseLong(std::string_view text) {
    return parseInteger<std::int64_t>(text);
}

std::optional<std::int32_t> tryParseInt(std::string_view text) {
    return parseInteger<std::int32_t>(text);
}

std::int64_t parseLong(std::string_view text) {
    auto value = tryParseLong(text);
    if (!value) {
        throw NotAnInteger();
    }
    return *value;
}

std::int32_t parseInt(std::string_view text) {
    auto value = tryParseInt(text);
    if (!value) {
        throw NotAnInteger();
    }
    return *value;
}

std::optional<double> parseDouble(std::string_view text) {
    // Surrounding spaces and control characters are ignored.
    std::size_t begin = 0;
    std::size_t end = text.size();
    while (begin < end && static_cast<unsigned char>(text[begin]) <= ' ') {
        begin++;
    }
    while (end > begin && static_cast<unsigned char>(text[end - 1]) <= ' ') {
        end--;
    }
    std::string_view body = text.substr(begin, end - begin);
    if (body.empty()) {
        return std::nullopt;
    }

    bool negative = false;
    if (body.front() == '+' || body.front() == '-') {
        negative = body.front() == '-';
        body.remove_prefix(1);
    }
    if (body == "Infinity") {
        double inf = std::numeric_limits<double>::infinity();
        return negative ? -inf : inf;
    }
    if (body == "NaN") {
        return std::numeric_limits<double>::quiet_NaN();
    }
    if (!body.empty()) {
        char last = body.back();
        if (last == 'f' || last == 'F' || last == 'd' || last == 'D') {
            body.remove_suffix(1);
        }
    }

    // digits [. digits] [e [sign] digits], with at least one mantissa digit.
    std::size_t i = 0;
    std::size_t mantissaDigits = 0;
    while (i < body.size() && isDigit(body[i])) {
        i++;
        mantissaDigits++;
    }
    if (i < body.size() && body[i] == '.') {
        i++;
        while (i < body.size() && isDigit(body[i])) {
            i++;
            mantissaDigits++;
        }
    }
    if (mantissaDigits == 0) {
        return std::nullopt;
    }
    if (i < body.size() && (body[i] == 'e' || body[i] == 'E')) {
        i++;
        if (i < body.size() && (body[i] == '+' || body[i] == '-')) {
            i++;
        }
        std::size_t exponentDigits = 0;
        while (i < body.size() && isDigit(body[i])) {
            i++;
            exponentDigits++;
        }
        if (exponentDigits == 0) {
            return std::nullopt;
        }
    }
    if (i != body.size()) {
        return std::nullopt;
    }

    // Already validated, so strtod reads all of it. It rounds correctly and
    // gives infinity or zero for out-of-range values, as wanted.
    std::string copy(body);
    double value = std::strtod(copy.c_str(), nullptr);
    return negative ? -value : value;
}

namespace {

/// The shortest digits that read back as the same double, in fixed notation.
std::string shortestFixed(double value) {
    char buffer[512];
    auto result = std::to_chars(buffer, buffer + sizeof buffer, value, std::chars_format::fixed);
    return std::string(buffer, result.ptr);
}

}  // namespace

std::string formatNumber(double value) {
    if (std::isinf(value)) {
        return value > 0 ? "inf" : "-inf";
    }
    if (value == std::rint(value) && std::fabs(value) < 1e17) {
        return std::to_string(static_cast<long long>(value));
    }
    std::string text = shortestFixed(value);
    if (text.find('.') != std::string::npos) {
        while (!text.empty() && text.back() == '0') {
            text.pop_back();
        }
        if (!text.empty() && text.back() == '.') {
            text.pop_back();
        }
    }
    return text;
}

std::string formatFixed(double value, int decimals) {
    if (std::isnan(value)) {
        return "NaN";
    }
    if (std::isinf(value)) {
        return value > 0 ? "Infinity" : "-Infinity";
    }
    std::string text = shortestFixed(value);
    bool negative = !text.empty() && text.front() == '-';
    if (negative) {
        text.erase(0, 1);
    }
    std::size_t dot = text.find('.');
    std::string whole = dot == std::string::npos ? text : text.substr(0, dot);
    std::string fraction = dot == std::string::npos ? std::string() : text.substr(dot + 1);
    std::size_t places = static_cast<std::size_t>(decimals);

    if (fraction.size() <= places) {
        fraction.append(places - fraction.size(), '0');
    } else {
        bool roundUp = fraction[places] >= '5';
        fraction.resize(places);
        if (roundUp) {
            std::string digits = whole + fraction;
            std::size_t i = digits.size();
            bool carry = true;
            while (carry && i > 0) {
                i--;
                if (digits[i] == '9') {
                    digits[i] = '0';
                } else {
                    digits[i]++;
                    carry = false;
                }
            }
            if (carry) {
                digits.insert(digits.begin(), '1');
            }
            whole = digits.substr(0, digits.size() - places);
            fraction = digits.substr(digits.size() - places);
        }
    }

    std::string out = negative ? "-" : "";
    out += whole;
    if (places > 0) {
        out += '.';
        out += fraction;
    }
    return out;
}

std::vector<std::string> splitWords(std::string_view line) {
    auto isSpace = [](char c) {
        return c == ' ' || c == '\t' || c == '\n' || c == '\v' || c == '\f' || c == '\r';
    };
    // Control characters at either end are dropped too, not only whitespace.
    std::size_t begin = 0;
    std::size_t end = line.size();
    while (begin < end && static_cast<unsigned char>(line[begin]) <= ' ') {
        begin++;
    }
    while (end > begin && static_cast<unsigned char>(line[end - 1]) <= ' ') {
        end--;
    }

    std::vector<std::string> words;
    std::size_t i = begin;
    while (i < end) {
        while (i < end && isSpace(line[i])) {
            i++;
        }
        std::size_t start = i;
        while (i < end && !isSpace(line[i])) {
            i++;
        }
        if (i > start) {
            words.emplace_back(line.substr(start, i - start));
        }
    }
    return words;
}

namespace {

struct GlobToken {
    enum class Kind { Literal, AnyByte, AnyRun, Set };
    Kind kind = Kind::Literal;
    unsigned char literal = 0;
    std::vector<std::pair<unsigned char, unsigned char>> ranges;  // for Set, inclusive

    bool matches(unsigned char c) const {
        switch (kind) {
            case Kind::Literal:
                return c == literal;
            case Kind::AnyByte:
                return true;
            case Kind::Set:
                for (auto [low, high] : ranges) {
                    if (c >= low && c <= high) {
                        return true;
                    }
                }
                return false;
            case Kind::AnyRun:
                break;
        }
        return false;
    }
};

std::vector<GlobToken> compileGlob(std::string_view glob) {
    std::vector<GlobToken> tokens;
    auto literal = [&](char c) {
        GlobToken token;
        token.literal = static_cast<unsigned char>(c);
        tokens.push_back(std::move(token));
    };

    for (std::size_t i = 0; i < glob.size(); i++) {
        char c = glob[i];
        if (c == '*') {
            tokens.push_back(GlobToken{GlobToken::Kind::AnyRun, 0, {}});
        } else if (c == '?') {
            tokens.push_back(GlobToken{GlobToken::Kind::AnyByte, 0, {}});
        } else if (c == '[') {
            std::size_t close = glob.find(']', i + 1);
            if (close == std::string_view::npos) {
                literal('[');
                continue;
            }
            // Everything inside is literal (including '^' and '\'), except a-z ranges.
            std::string_view set = glob.substr(i + 1, close - i - 1);
            GlobToken token{GlobToken::Kind::Set, 0, {}};
            for (std::size_t j = 0; j < set.size();) {
                auto low = static_cast<unsigned char>(set[j]);
                if (j + 2 < set.size() && set[j + 1] == '-') {
                    token.ranges.emplace_back(low, static_cast<unsigned char>(set[j + 2]));
                    j += 3;
                } else {
                    token.ranges.emplace_back(low, low);
                    j++;
                }
            }
            tokens.push_back(std::move(token));
            i = close;
        } else if (c == '\\') {
            if (i + 1 < glob.size()) {
                literal(glob[++i]);
            }
        } else {
            literal(c);
        }
    }
    return tokens;
}

}  // namespace

bool globMatch(std::string_view pattern, std::string_view text) {
    std::vector<GlobToken> tokens = compileGlob(pattern);
    constexpr std::size_t none = static_cast<std::size_t>(-1);

    // Every token but * eats exactly one byte, so the classic backtrack-to-last-star works.
    std::size_t t = 0;
    std::size_t s = 0;
    std::size_t starToken = none;
    std::size_t starText = 0;
    while (s < text.size()) {
        if (t < tokens.size() && tokens[t].kind == GlobToken::Kind::AnyRun) {
            starToken = t++;
            starText = s;
        } else if (t < tokens.size() && tokens[t].matches(static_cast<unsigned char>(text[s]))) {
            t++;
            s++;
        } else if (starToken != none) {
            t = starToken + 1;
            s = ++starText;
        } else {
            return false;
        }
    }
    while (t < tokens.size() && tokens[t].kind == GlobToken::Kind::AnyRun) {
        t++;
    }
    return t == tokens.size();
}
