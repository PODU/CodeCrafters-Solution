#pragma once

#include <cstddef>
#include <cstdint>
#include <map>
#include <string>
#include <variant>
#include <vector>

// Bencode, the format torrent files and trackers use. Decoded values are:
//   strings      -> std::string holding raw bytes (they're often binary, like piece hashes)
//   integers     -> int64_t
//   lists        -> std::vector<Value>
//   dictionaries -> std::map<std::string, Value>, keys as raw bytes
//
// std::map orders std::string keys bytewise (as unsigned chars), which is the
// order bencode wants, so re-encoding gives back the exact bytes. The info hash
// depends on that.

struct Value;
using List = std::vector<Value>;
using Dict = std::map<std::string, Value>;

struct Value {
    std::variant<std::string, int64_t, List, Dict> data;

    Value(std::string text) : data(std::move(text)) {}
    Value(int64_t number) : data(number) {}
    Value(List list) : data(std::move(list)) {}
    Value(Dict dict) : data(std::move(dict)) {}

    bool is_string() const { return std::holds_alternative<std::string>(data); }
    bool is_integer() const { return std::holds_alternative<int64_t>(data); }
    bool is_list() const { return std::holds_alternative<List>(data); }
    bool is_dict() const { return std::holds_alternative<Dict>(data); }

    // These throw std::invalid_argument when the value is some other type.
    const std::string& as_string() const;
    int64_t as_integer() const;
    const List& as_list() const;
    const Dict& as_dict() const;

    // The entry for key in a dictionary, or nullptr when it isn't there.
    const Value* find(const std::string& key) const;
};

namespace bencode {

// Decodes exactly one value, which must take up all of data.
Value decode(const std::string& data);

// Decodes one value from the start, and reports where it ended. Some messages have raw bytes after it.
Value decode_prefix(const std::string& data, std::size_t& end);

std::string encode(const Value& value);

}  // namespace bencode
