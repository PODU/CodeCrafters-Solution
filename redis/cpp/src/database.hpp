#pragma once

#include <compare>
#include <condition_variable>
#include <cstdint>
#include <deque>
#include <mutex>
#include <optional>
#include <string>
#include <unordered_map>
#include <variant>
#include <vector>

#include "common.hpp"
#include "sorted_set.hpp"

using List = std::deque<std::string>;

struct StreamId {
    std::int64_t millis = 0;
    std::int64_t sequence = 0;

    auto operator<=>(const StreamId&) const = default;
    std::string toString() const;
};

struct StreamEntry {
    StreamId id;
    std::vector<std::string> fields;
};

struct Stream {
    std::vector<StreamEntry> entries;
    StreamId lastId;
};

using Value = std::variant<std::string, List, Stream, SortedSet>;

/**
 * The keyspace. Like real Redis, only one command runs at a time: callers hold
 * `mutex` for the whole command. Blocking commands wait on it, releasing it
 * meanwhile, and every change calls notifyAll() so that they check again.
 */
class Database {
public:
    std::mutex mutex;

    /// The value, or null if the key is missing or has expired.
    Value* get(const std::string& key);

    /// Same as get(key), but complains if the key holds some other kind of value.
    template <class T>
    T* get(const std::string& key) {
        Value* value = get(key);
        if (value == nullptr) {
            return nullptr;
        }
        T* typed = std::get_if<T>(value);
        if (typed == nullptr) {
            throw CommandError::wrongType();
        }
        return typed;
    }

    /// Stores a value and leaves any expiry alone. SET clears it separately.
    /// The returned reference stays valid until the key is removed or replaced.
    Value& put(const std::string& key, Value value);

    /// Stores an empty T under key and returns it, for filling in.
    template <class T>
    T& create(const std::string& key) {
        return std::get<T>(put(key, Value(std::in_place_type<T>)));
    }

    void expireAt(const std::string& key, std::optional<std::int64_t> deadline);
    bool remove(const std::string& key);

    /// Call after changing a value in place, like pushing onto a list.
    void touch(const std::string& key);

    std::int64_t version(const std::string& key) const;
    std::vector<std::string> keys();
    std::string typeOf(const std::string& key);

    // The caller must hold `mutex` for these.
    void notifyAll();
    void waitFor(std::int64_t millis);
    void waitForever();

private:
    std::unordered_map<std::string, Value> values_;
    std::unordered_map<std::string, std::int64_t> expiresAt_;

    // Bumped on every change to a key. WATCH remembers these, and EXEC compares.
    std::unordered_map<std::string, std::int64_t> versions_;

    std::condition_variable_any changed_;
};
