#pragma once

#include <cstdint>
#include <iterator>
#include <string>
#include <string_view>
#include <vector>

#include "common.hpp"

/// Builds replies in the Redis wire format. Strings are raw bytes throughout.
namespace resp {

inline const std::string OK = "+OK\r\n";
inline const std::string NULL_BULK = "$-1\r\n";
inline const std::string NULL_ARRAY = "*-1\r\n";
inline const std::string EMPTY_ARRAY = "*0\r\n";

std::string simple(std::string_view text);
std::string error(std::string_view message);
std::string integer(std::int64_t value);
std::string bulk(std::string_view text);

/// An array whose items are already encoded.
std::string array(const std::vector<std::string>& encodedItems);

/// An array of bulk strings. That's also exactly how a command looks on the wire.
template <class Iterator>
std::string bulkArray(Iterator first, Iterator last) {
    std::string out = "*" + std::to_string(std::distance(first, last)) + "\r\n";
    for (; first != last; ++first) {
        out += bulk(*first);
    }
    return out;
}

inline std::string bulkArray(const std::vector<std::string>& items) {
    return bulkArray(items.begin(), items.end());
}

bool isError(const Reply& reply);

}  // namespace resp
