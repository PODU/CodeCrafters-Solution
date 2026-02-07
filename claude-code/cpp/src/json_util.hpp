#pragma once

#include <climits>
#include <cmath>
#include <cstdlib>
#include <string>

#include <nlohmann/json.hpp>

#include "text.hpp"

/**
 * JSON for the conversation and tool specifications. ordered_json keeps keys in
 * the order they were added, like Jackson does, so requests are written the same
 * way the Java version writes them.
 */
using Json = nlohmann::ordered_json;

/**
 * Lenient reads in the style of Jackson's JsonNode.path(), asText() and asInt(),
 * which the Java version uses to read model replies without throwing.
 */
namespace jsonutil {

/** The "missing" node: what path() returns for a field that isn't there. */
template <class J>
const J& missing() {
    static const J node(J::value_t::discarded);
    return node;
}

template <class J>
bool isMissing(const J& node) {
    return node.is_discarded();
}

/** node.path(field): the field's value, or the missing node. Never throws. */
template <class J>
const J& path(const J& node, const std::string& field) {
    if (node.is_object()) {
        auto it = node.find(field);
        if (it != node.end()) {
            return *it;
        }
    }
    return missing<J>();
}

/** node.has(field) */
template <class J>
bool has(const J& node, const std::string& field) {
    return node.is_object() && node.find(field) != node.end();
}

/** node.asText(): strings as they are, scalars as text, null as "null", containers and missing as "". */
template <class J>
std::string asText(const J& node) {
    if (node.is_discarded() || node.is_object() || node.is_array()) return "";
    if (node.is_string()) return node.template get<std::string>();
    if (node.is_null()) return "null";
    return node.dump();
}

/** node.asText(defaultValue): like asText(), but null and missing give the default. */
template <class J>
std::string asText(const J& node, const std::string& defaultValue) {
    if (node.is_discarded() || node.is_null()) return defaultValue;
    return asText(node);
}

/** node.asInt(defaultValue): numbers, numeric strings and booleans convert; anything else gives the default. */
template <class J>
int asInt(const J& node, int defaultValue) {
    auto clamp = [](double value) {
        if (std::isnan(value)) return 0;
        if (value >= static_cast<double>(INT_MAX)) return INT_MAX;
        if (value <= static_cast<double>(INT_MIN)) return INT_MIN;
        return static_cast<int>(value);
    };
    if (node.is_number_integer()) {
        return static_cast<int>(node.template get<long long>());  // narrows like Java's (int) long
    }
    if (node.is_number_float()) {
        return clamp(node.template get<double>());
    }
    if (node.is_boolean()) {
        return node.template get<bool>() ? 1 : 0;
    }
    if (node.is_string()) {
        std::string s = text::strip(node.template get<std::string>());
        if (!s.empty() && s[0] == '+') s.erase(0, 1);
        if (s.empty()) return defaultValue;
        char* end = nullptr;
        long long whole = std::strtoll(s.c_str(), &end, 10);
        if (*end == '\0') {
            return (whole >= INT_MIN && whole <= INT_MAX) ? static_cast<int>(whole) : defaultValue;
        }
        double real = std::strtod(s.c_str(), &end);
        return *end == '\0' ? clamp(real) : defaultValue;
    }
    return defaultValue;
}

}  // namespace jsonutil
